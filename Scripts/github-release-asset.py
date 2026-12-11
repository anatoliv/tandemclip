#!/usr/bin/env python3
"""Plan a release handoff and verify an anonymous Homebrew download before a mirror push."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import time
from urllib.error import URLError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener


REPOSITORY = "anatoliv/tandemclip"
API = f"https://api.github.com/repos/{REPOSITORY}"
DOWNLOAD = f"https://github.com/{REPOSITORY}/releases/download"
WEBSITE_CASK = 'https://tandemclip.com/TandemClip_#{version.csv.first}_aarch64.dmg'
GITHUB_CASK = DOWNLOAD + '/v#{version.csv.first}/TandemClip_#{version.csv.first}_aarch64.dmg'
SPARKLE_LIVECHECK = re.compile(
    r'^  livecheck do\n'
    r'    url "https://tandemclip\.com/appcast\.xml"\n'
    r'    strategy :sparkle\n'
    r'  end$', re.MULTILINE
)
VERSION = re.compile(r"(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\Z", re.ASCII)
SHA256 = re.compile(r"[0-9a-f]{64}\Z")
COMMIT = re.compile(r"[0-9a-f]{40}\Z")
MAX_DMG = 1_073_741_824


class Refused(ValueError):
    pass


def require(ok, note):
    if not ok:
        raise Refused(note)


def unique_object(items):
    result = {}
    for key, value in items:
        require(key not in result, "ambiguous duplicate metadata field")
        result[key] = value
    return result


def one_field(text, key):
    fields = re.findall(rf'^\s+{key} "([^"\n]+)"\s*$', text, re.MULTILINE)
    require(len(fields) == 1, f"missing or ambiguous cask {key}")
    return fields[0]


def parse_cask(text):
    # The real cask has a second url inside its explicit Sparkle livecheck.
    # Ignore only that known block, not any similarly indented extra field.
    text, livechecks = SPARKLE_LIVECHECK.subn("", text)
    require(livechecks <= 1, "ambiguous cask Sparkle livecheck")
    return tuple(one_field(text, k) for k in ("version", "sha256", "url"))


def website_cask(text):
    # A release is prepared with the cask on the website URL: check_pins accepts only
    # that form, and the GitHub URL is a cutover made after publication. Restore
    # exactly the template the cutover writes (the inverse of its replace in main)
    # and refuse any other download URL.
    if parse_cask(text)[2] == GITHUB_CASK:
        text = text.replace(f'url "{GITHUB_CASK}"', f'url "{WEBSITE_CASK}"', 1)
    require(parse_cask(text)[2] == WEBSITE_CASK,
            "cask download URL is neither the website nor the GitHub release form")
    return text


def manifest_identity(path):
    with path.open("rb") as f:
        raw = f.read(16_385)
    require(len(raw) <= 16_384, "prepared manifest is too large")
    obj = json.loads(raw, object_pairs_hook=unique_object)
    version, build, source = (obj[k] for k in ("version", "build", "source_commit"))
    require(obj["schema"] == 1 and bool(VERSION.fullmatch(version))
            and tuple(map(int, version.split("."))) > (0, 25, 5)
            and bool(re.fullmatch(r"[1-9][0-9]*", build)) and bool(COMMIT.fullmatch(source))
            and obj["release"] == f"com.tandemclip@{version}+{build}.{source}",
            "prepared release identity is not an eligible future release")
    file = obj["files"]["dmg"]
    require(type(file["bytes"]) is int and 0 < file["bytes"] <= MAX_DMG
            and bool(SHA256.fullmatch(file["sha256"])), "prepared DMG identity is invalid")
    cask_sha, site_sha = (obj["files"][key]["sha256"] for key in ("cask", "site"))
    require(all(SHA256.fullmatch(value) for value in (cask_sha, site_sha)),
            "prepared website/cask identity is invalid")
    filename = f"TandemClip_{version}_aarch64.dmg"
    return {"source": source, "version": version, "build": build, "tag": f"v{version}",
            "name": filename, "bytes": file["bytes"], "sha256": file["sha256"],
            "cask_sha256": cask_sha, "site_sha256": site_sha}


def check_cask(identity, text, url):
    require(parse_cask(text) == (f'{identity["version"]},{identity["build"]}',
                                 identity["sha256"], url),
            "cask variant, version/build or SHA-256 differs from the prepared release")


def read_digest(stream, expected_size, timeout):
    end = time.monotonic() + timeout
    sha = hashlib.sha256()
    found = 0
    read = getattr(stream, "read1", stream.read)
    while chunk := read(min(1024 * 1024, expected_size + 1 - found)):
        found += len(chunk)
        require(found <= expected_size and time.monotonic() < end,
                "download exceeds size or time limit")
        sha.update(chunk)
    require(found == expected_size, "DMG byte length differs")
    return sha.hexdigest()


def git(repo, *args):
    return subprocess.run(["git", "-C", str(repo), *args], check=True,
                          capture_output=True, timeout=15).stdout


def private_release(repo, identity):
    # Normal release recording either tags the prepared source or its immediate
    # child that records only the public website and cask pins.
    tag = git(repo, "rev-parse", f'refs/tags/{identity["tag"]}^{{commit}}').decode().strip()
    git(repo, "merge-base", "--is-ancestor", tag, "HEAD")
    if tag != identity["source"]:
        parent_line = git(repo, "rev-list", "--parents", "-n", "1", tag).decode().split()
        require(parent_line == [tag, identity["source"]], "private release tag is not from the prepared source")
        paths = set(git(repo, "diff", "--name-only", identity["source"], tag).decode().splitlines())
        require(paths and paths <= {"Casks/tandemclip.rb", "site/index.html"},
                "private release record includes files other than the website and cask pins")
    check_pins(repo, tag, identity)
    return tag


def check_pins(repo, revision, identity):
    cask = git(repo, "show", f"{revision}:Casks/tandemclip.rb")
    site = git(repo, "show", f"{revision}:site/index.html")
    require(hashlib.sha256(cask).hexdigest() == identity["cask_sha256"]
            and hashlib.sha256(site).hexdigest() == identity["site_sha256"],
            "snapshot website and cask bytes differ from the prepared release")
    check_cask(identity, cask.decode(), WEBSITE_CASK)
    return cask


def local_snapshot(repo, tip, public_commit, source_record, identity):
    require(bool(COMMIT.fullmatch(tip)) and bool(COMMIT.fullmatch(public_commit))
            and public_commit not in {source_record, identity["source"]},
            "public snapshot commit is invalid")
    require(public_commit == tip, "public main is no longer the verified website-cask snapshot")
    subject = git(repo, "show", "-s", "--format=%s", public_commit).decode().strip()
    require(subject == f"sync from source ({source_record[:12]})",
            "public snapshot does not identify the private release record")
    info = plistlib.loads(git(repo, "show", f"{public_commit}:Packaging/Info.plist"))
    require((info["CFBundleShortVersionString"], str(info["CFBundleVersion"])) ==
            (identity["version"], identity["build"]), "public snapshot version/build differs")
    return check_pins(repo, public_commit, identity)


class SafeRedirect(HTTPRedirectHandler):
    def __init__(self, allow_download):
        self.allow_download = allow_download

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        new = urlsplit(newurl)
        if (not self.allow_download or new.scheme != "https" or new.netloc not in (
            "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"
        )):
            raise Refused("unexpected redirect on GitHub request")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def open_public(url, *, download=False):
    # Do not consume a token, netrc, CLI config or proxy environment.
    headers = {"User-Agent": "TandemClip-Homebrew-release-verification",
               "Accept-Encoding": "identity"}
    if not download:
        headers.update({"Accept": "application/vnd.github+json",
                        "X-GitHub-Api-Version": "2022-11-28"})
    opener = build_opener(ProxyHandler({}), SafeRedirect(download))
    return opener.open(Request(url, headers=headers), timeout=10)


def metadata(url):
    with open_public(url) as response:
        require(response.status == 200, "public metadata is unavailable")
        raw = response.read(2_097_153)
    require(len(raw) <= 2_097_152, "public metadata exceeds budget")
    return json.loads(raw, object_pairs_hook=unique_object)


def remote_digest(url, size):
    with open_public(url, download=True) as response:
        require(response.status == 200, "anonymous complete download unavailable")
        return read_digest(response, size, 120)


def positive_id(value):
    return type(value) is int and value > 0


def resolve_public_tag(tag, get):
    # The commits endpoint also accepts a branch of this name. Require a real
    # tag ref, then peel only verified annotated objects to an exact commit.
    ref = f"refs/tags/{tag}"
    value = get(f"{API}/git/ref/tags/{tag}")
    require(value["ref"] == ref, "GitHub did not return the requested public tag ref")
    obj = value["object"]
    seen = set()
    for _ in range(6):
        kind, sha = obj["type"], obj["sha"]
        require(isinstance(sha, str) and bool(COMMIT.fullmatch(sha)), "invalid public tag object SHA")
        if kind == "commit":
            return sha
        require(kind == "tag" and sha not in seen, "invalid or repeated annotated public tag")
        seen.add(sha)
        tagged = get(f"{API}/git/tags/{sha}")
        require(tagged["sha"] == sha, "annotated public tag identity differs")
        obj = tagged["object"]
    raise Refused("annotated public tag depth exceeds budget")


def verify(identity, public_commit, get=metadata, download=remote_digest):
    tag = identity["tag"]
    url = f'{DOWNLOAD}/{tag}/{identity["name"]}'
    release_url = f"{API}/releases/tags/{tag}"

    def published_identity():
        release = get(release_url)
        require(release["tag_name"] == tag and release["draft"] is False
                and release["prerelease"] is False and bool(release["published_at"])
                and positive_id(release["id"]), "no matching stable public release")
        require(resolve_public_tag(tag, get) == public_commit, "public tag resolves to a different commit")
        matches = [a for a in release["assets"] if a["name"] == identity["name"]]
        require(len(matches) == 1, "matching uploaded asset missing or ambiguous")
        asset = matches[0]
        require(asset["browser_download_url"] == url and asset["state"] == "uploaded"
                and positive_id(asset["id"]) and type(asset["size"]) is int and asset["size"] == identity["bytes"]
                and asset.get("digest") in (None, f'sha256:{identity["sha256"]}'),
                "public asset identity differs from prepared DMG")
        return release["id"], asset["id"]

    entry = published_identity()
    require(download(url, identity["bytes"]) == identity["sha256"],
            "anonymous DMG SHA-256 does not match prepared DMG")
    require(published_identity() == entry, "public release or asset changed during verification")
    return {"release_id": entry[0], "asset_id": entry[1], "url": url,
            "source_commit": identity["source"], "public_commit": public_commit,
            "tag": tag, "version": identity["version"], "build": identity["build"],
            "bytes": identity["bytes"], "sha256": identity["sha256"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode", required=True)
    plan = modes.add_parser("plan", help="compare the locally prepared DMG and show the handoff")
    plan.add_argument("--dmg", type=Path, required=True)
    check = modes.add_parser("verify-cask", help="read-only gate for a prospective GitHub cask")
    check.add_argument("--cask", type=Path, required=True)
    check.add_argument("--private-source", type=Path, required=True)
    check.add_argument("--public-mirror", type=Path, required=True)
    check.add_argument("--public-tip", required=True)
    check.add_argument("--public-snapshot", required=True)
    check.add_argument("--publishing-snapshot", action="store_true",
                       help="require the private release record to differ by the cask alone")
    for sub in (plan, check):
        sub.add_argument("--prepared-manifest", type=Path, required=True)
    prep = modes.add_parser("prepare-cask", help="release prep: require the website cask URL")
    prep.add_argument("--cask", type=Path, required=True)
    prep.add_argument("--write", action="store_true",
                      help="restore a GitHub-form URL to the website form in place")
    args = parser.parse_args()
    try:
        if args.mode == "prepare-cask":
            text = args.cask.read_bytes().decode()
            prepared = website_cask(text)
            if args.write and prepared != text:
                args.cask.write_bytes(prepared.encode())
                print("cask download URL restored to the website form")
            return 0
        identity = manifest_identity(args.prepared_manifest)
        if args.mode == "plan":
            require(args.dmg.name == identity["name"] and args.dmg.is_file(),
                    "local DMG filename differs from the prepared release")
            with args.dmg.open("rb") as f:
                require(read_digest(f, identity["bytes"], 120) == identity["sha256"],
                        "local DMG SHA-256 differs from the prepared release")
            print(json.dumps(dict(identity, cask_url=GITHUB_CASK), sort_keys=True))
        else:
            cask = args.cask.read_bytes()
            check_cask(identity, cask.decode(), GITHUB_CASK)
            record = private_release(args.private_source, identity)
            if args.publishing_snapshot:
                require(git(args.private_source, "diff", "--name-only", "-z", record, "HEAD")
                        == b"Casks/tandemclip.rb\0",
                        "private release record and candidate must differ only by the cask")
            previous = local_snapshot(args.public_mirror, args.public_tip, args.public_snapshot, record, identity)
            require(cask == previous.replace(f'url "{WEBSITE_CASK}"'.encode(),
                                              f'url "{GITHUB_CASK}"'.encode(), 1),
                    "only the prepared cask download URL may change")
            receipt = verify(identity, args.public_snapshot)
            print(json.dumps(dict(receipt, private_release_record=record), sort_keys=True))
        return 0
    except (Refused, KeyError, TypeError, ValueError, OSError, URLError, subprocess.SubprocessError) as error:
        # An HTTP error can include a signed redirect URL. Only print bounded known diagnostics.
        note = str(error) if isinstance(error, Refused) else type(error).__name__
        print(f"GitHub DMG gate refused: {note}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
