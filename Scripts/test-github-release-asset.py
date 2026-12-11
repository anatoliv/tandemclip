#!/usr/bin/env python3
from copy import deepcopy
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from urllib.error import HTTPError
from unittest import mock


SCRIPT = Path(__file__).resolve().with_name("github-release-asset.py")
SPEC = importlib.util.spec_from_file_location("github_release_asset", SCRIPT)
asset = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(asset)
DMG = b"synthetic DMG bytes, not a distribution artifact"
SHA = hashlib.sha256(DMG).hexdigest()
VERSION, BUILD, TAG = "0.25.6", "68", "v0.25.6"
NAME = "TandemClip_0.25.6_aarch64.dmg"
SITE = b"fixture download page"


LIVECHECK = """  livecheck do
    url "https://tandemclip.com/appcast.xml"
    strategy :sparkle
  end
"""


def cask(url):
    return (f'cask "tandemclip" do\n  version "{VERSION},{BUILD}"\n'
            f'  sha256 "{SHA}"\n  url "{url}"\n\n{LIVECHECK}end\n')


def manifest(source, version=VERSION):
    return {"schema": 1, "source_commit": source, "version": version, "build": BUILD,
            "release": f"com.tandemclip@{version}+{BUILD}.{source}",
            "files": {"dmg": {"bytes": len(DMG), "sha256": SHA},
                      "cask": {"sha256": hashlib.sha256(cask(asset.WEBSITE_CASK).encode()).hexdigest()},
                      "site": {"sha256": hashlib.sha256(SITE).hexdigest()}}}


class AssetTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.source, self.public = "1" * 40, "2" * 40
        self.path = self.root / "manifest.json"
        self.path.write_text(json.dumps(manifest(self.source)))
        self.expected = asset.manifest_identity(self.path)
        self.url = f"{asset.DOWNLOAD}/{TAG}/{NAME}"
        self.release = {"id": 11, "tag_name": TAG, "draft": False, "prerelease": False,
                        "published_at": "2026-11-29T12:00:00Z", "assets": [{
                            "id": 22, "name": NAME, "state": "uploaded", "size": len(DMG),
                            "browser_download_url": self.url, "digest": f"sha256:{SHA}"}]}
        self.download = mock.Mock(return_value=SHA)
        self.tag_ref = {"ref": f"refs/tags/{TAG}", "object": {"type": "commit", "sha": self.public}}
        self.annotated = {}

    def metadata(self, url):
        if url == f"{asset.API}/releases/tags/{TAG}":
            return deepcopy(self.release)
        if url == f"{asset.API}/git/ref/tags/{TAG}":
            return deepcopy(self.tag_ref)
        if url in self.annotated:
            return deepcopy(self.annotated[url])
        self.fail(f"unexpected metadata request {url}")

    def test_website_and_github_download_urls_are_distinct_from_sparkle_livecheck(self):
        for url in (asset.WEBSITE_CASK, asset.GITHUB_CASK):
            with self.subTest(url=url):
                self.assertEqual(asset.parse_cask(cask(url)), (f"{VERSION},{BUILD}", SHA, url))

    def test_unexpected_urls_and_duplicate_sparkle_scopes_are_refused(self):
        good = cask(asset.GITHUB_CASK)
        for extra in ('  url "https://example.invalid/second"\n',
                      '    url "https://example.invalid/second"\n'):
            with self.subTest(extra=extra), self.assertRaisesRegex(asset.Refused, "ambiguous cask url"):
                asset.parse_cask(good.replace(LIVECHECK, extra + LIVECHECK))
        with self.assertRaisesRegex(asset.Refused, "ambiguous cask Sparkle livecheck"):
            asset.parse_cask(good.replace(LIVECHECK, LIVECHECK * 2))
        with self.assertRaisesRegex(asset.Refused, "ambiguous cask url"):
            asset.parse_cask(good.replace("tandemclip.com/appcast.xml", "example.invalid/appcast.xml"))

    def test_ready_public_asset_passes_and_returns_provenance(self):
        verified = asset.verify(self.expected, self.public, self.metadata, self.download)
        self.assertEqual((verified["release_id"], verified["asset_id"], verified["sha256"]), (11, 22, SHA))
        self.download.assert_called_once_with(self.url, len(DMG))

    def test_annotated_tag_peels_verified_tag_objects(self):
        first, second = "3" * 40, "4" * 40
        self.tag_ref["object"] = {"type": "tag", "sha": first}
        self.annotated[f"{asset.API}/git/tags/{first}"] = {
            "sha": first, "object": {"type": "tag", "sha": second}}
        self.annotated[f"{asset.API}/git/tags/{second}"] = {
            "sha": second, "object": {"type": "commit", "sha": self.public}}
        self.assertEqual(asset.verify(self.expected, self.public, self.metadata, self.download)["asset_id"], 22)
        self.annotated[f"{asset.API}/git/tags/{second}"]["sha"] = first
        with self.assertRaisesRegex(asset.Refused, "identity differs"):
            asset.verify(self.expected, self.public, self.metadata, self.download)

    def test_branch_or_absent_tag_does_not_fall_back_to_commit_lookup(self):
        self.tag_ref["ref"] = f"refs/heads/{TAG}"
        with self.assertRaisesRegex(asset.Refused, "requested public tag"):
            asset.verify(self.expected, self.public, self.metadata, self.download)
        def absent(url):
            if url.endswith(f"/git/ref/tags/{TAG}"):
                with io.BytesIO() as f:
                    raise HTTPError(url, 404, "no tag", None, f)
            return self.metadata(url)
        with self.assertRaises(HTTPError) as exc:
            asset.verify(self.expected, self.public, absent, self.download)
        exc.exception.close()
        self.download.assert_not_called()

    def test_missing_or_private_never_downloads(self):
        for code in (403, 404):
            with self.subTest(code=code), io.BytesIO() as body:
                error = HTTPError(self.url, code, "fixture", None, body)
                with self.assertRaises(HTTPError):
                    asset.verify(self.expected, self.public, mock.Mock(side_effect=error), self.download)
                error.close()
        for key in ("draft", "prerelease"):
            self.release[key] = True
            with self.assertRaises(asset.Refused):
                asset.verify(self.expected, self.public, self.metadata, self.download)
            self.release[key] = False
        self.release["assets"] = []
        with self.assertRaises(asset.Refused):
            asset.verify(self.expected, self.public, self.metadata, self.download)
        self.download.assert_not_called()

    def test_wrong_public_tag_or_asset_provenance(self):
        with self.assertRaisesRegex(asset.Refused, "different commit"):
            asset.verify(self.expected, "0" * 40, self.metadata, self.download)
        for key, value in (("name", "wrong.dmg"), ("state", "starter"), ("size", 1),
                           ("browser_download_url", "https://example.invalid/foo"),
                           ("digest", "sha256:" + "0" * 64)):
            with self.subTest(key=key):
                original = self.release["assets"][0][key]
                self.release["assets"][0][key] = value
                with self.assertRaises(asset.Refused):
                    asset.verify(self.expected, self.public, self.metadata, self.download)
                self.release["assets"][0][key] = original
        self.download.assert_not_called()

    def test_wrong_complete_hash_and_race_after_download(self):
        self.download.return_value = "0" * 64
        with self.assertRaisesRegex(asset.Refused, "SHA-256"):
            asset.verify(self.expected, self.public, self.metadata, self.download)
        def replaced(*args):
            self.release["assets"][0]["id"] += 1
            return SHA
        with self.assertRaisesRegex(asset.Refused, "changed"):
            asset.verify(self.expected, self.public, self.metadata, replaced)

    def test_stream_rejects_short_oversize_and_complete_wrong_bytes(self):
        self.assertEqual(asset.read_digest(io.BytesIO(DMG), len(DMG), 1), SHA)
        for size in (len(DMG) - 1, len(DMG) + 1):
            with self.assertRaises(asset.Refused):
                asset.read_digest(io.BytesIO(DMG), size, 1)
        self.assertNotEqual(asset.read_digest(io.BytesIO(b"x" * len(DMG)), len(DMG), 1), SHA)

    def test_plan_cli_never_fetches_and_refuses_an_existing_release(self):
        path = self.root / NAME
        path.write_bytes(DMG)
        cmd = [sys.executable, str(SCRIPT), "plan", "--prepared-manifest", str(self.path), "--dmg", str(path)]
        result = subprocess.run(cmd, capture_output=True, text=True, check=True)
        self.assertEqual(json.loads(result.stdout)["tag"], TAG)
        path.write_bytes(b"x" * len(DMG))
        self.assertNotEqual(subprocess.run(cmd, capture_output=True).returncode, 0)
        self.path.write_text(json.dumps(manifest(self.source, "0.25.5")))
        self.assertNotEqual(subprocess.run(cmd, capture_output=True).returncode, 0)

    def test_private_tag_and_filtered_public_record_bind_build_and_source(self):
        private, public = [self.root / name for name in ("private", "public")]
        for repo in (private, public):
            repo.mkdir()
            asset.git(repo, "init", "-q", "-b", "main")
            asset.git(repo, "config", "user.email", "verifier@example.test")
            asset.git(repo, "config", "user.name", "Verifier")
            (repo / "Casks").mkdir()
            (repo / "Packaging").mkdir()
            (repo / "site").mkdir()
            (repo / "site/index.html").write_bytes(SITE)
            (repo / "Packaging/Info.plist").write_bytes(plistlib.dumps({
                "CFBundleShortVersionString": VERSION, "CFBundleVersion": BUILD}))
        def commit(repo, msg):
            asset.git(repo, "add", ".")
            asset.git(repo, "commit", "-qm", msg)
            return asset.git(repo, "rev-parse", "HEAD").decode().strip()
        (private / "Casks/tandemclip.rb").write_text("prior pin")
        source = commit(private, "prepared source")
        self.path.write_text(json.dumps(manifest(source)))
        want = asset.manifest_identity(self.path)
        (private / "Casks/tandemclip.rb").write_text(cask(asset.WEBSITE_CASK))
        record = commit(private, "release record")
        asset.git(private, "tag", TAG, record)
        self.assertEqual(asset.private_release(private, want), record)
        (public / "Casks/tandemclip.rb").write_text(cask(asset.WEBSITE_CASK))
        snapshot = commit(public, f"sync from source ({record[:12]})")
        self.assertEqual(asset.local_snapshot(public, snapshot, snapshot, record, want),
                         cask(asset.WEBSITE_CASK).encode())
        with self.assertRaisesRegex(asset.Refused, "private release record"):
            asset.local_snapshot(public, snapshot, snapshot, source, want)
        with self.assertRaisesRegex(asset.Refused, "version/build"):
            asset.local_snapshot(public, snapshot, snapshot, record, dict(want, build="99"))
        with self.assertRaisesRegex(asset.Refused, "no longer"):
            asset.local_snapshot(public, "8" * 40, snapshot, record, want)
        with self.assertRaisesRegex(asset.Refused, "not from the prepared source"):
            asset.private_release(private, dict(want, source="0" * 40))

    def test_cask_requires_exact_tuple_hash_and_url(self):
        asset.check_cask(self.expected, cask(asset.GITHUB_CASK), asset.GITHUB_CASK)
        for wrong in (cask(asset.WEBSITE_CASK), cask(asset.GITHUB_CASK).replace("68", "99"),
                      cask(asset.GITHUB_CASK).replace(SHA, "0" * 64)):
            with self.assertRaises(asset.Refused):
                asset.check_cask(self.expected, wrong, asset.GITHUB_CASK)

    def test_release_prep_restores_only_the_github_template_to_the_website_url(self):
        website_url = "https://tandemclip.com/TandemClip_#{version.csv.first}_aarch64.dmg"
        self.assertEqual(asset.website_cask(cask(asset.GITHUB_CASK)), cask(website_url))
        self.assertEqual(asset.website_cask(cask(website_url)), cask(website_url))
        # The cutover in main() is the exact inverse, so the round trip is byte-exact.
        restored = asset.website_cask(cask(asset.GITHUB_CASK))
        self.assertEqual(restored.replace(f'url "{asset.WEBSITE_CASK}"', f'url "{asset.GITHUB_CASK}"', 1),
                         cask(asset.GITHUB_CASK))
        for wrong in (cask("https://example.invalid/TandemClip.dmg"),
                      cask(asset.GITHUB_CASK.replace("anatoliv/", "someone/")),
                      cask(asset.GITHUB_CASK).replace(LIVECHECK, '  url "https://example.invalid/x"\n' + LIVECHECK),
                      cask(asset.GITHUB_CASK).replace("strategy :sparkle", "regex(/x/)\n    strategy :sparkle"),
                      f'# url "{asset.GITHUB_CASK}"\n' + cask("https://example.invalid/TandemClip.dmg")):
            with self.subTest(wrong=wrong), self.assertRaises(asset.Refused):
                asset.website_cask(wrong)

    def test_prepare_cask_cli_checks_read_only_and_writes_only_when_asked(self):
        path = self.root / "tandemclip.rb"
        def run(*extra):
            return subprocess.run([sys.executable, str(SCRIPT), "prepare-cask", "--cask", str(path), *extra],
                                  capture_output=True, text=True, timeout=30)
        path.write_text(cask(asset.GITHUB_CASK))
        self.assertEqual(run().returncode, 0)
        self.assertEqual(path.read_text(), cask(asset.GITHUB_CASK))
        self.assertEqual(run("--write").returncode, 0)
        self.assertEqual(path.read_text(), cask(asset.WEBSITE_CASK))
        path.write_text(cask("https://example.invalid/TandemClip.dmg"))
        for extra in ((), ("--write",)):
            result = run(*extra)
            self.assertEqual(result.returncode, 1)
            self.assertIn("neither the website nor the GitHub release form", result.stderr)
            self.assertEqual(path.read_text(), cask("https://example.invalid/TandemClip.dmg"))
        path.unlink()
        self.assertEqual(run().returncode, 1)


if __name__ == "__main__":
    unittest.main()
