#!/usr/bin/env bash
# test-release-cask-url.sh: drive the real Scripts/release.sh PREPARE_RELEASE=1 against
# Homebrew casks in each URL form, and run its real step 4b cask sync, to prove a prepare
# leaves the cask on the website download URL that github-release-asset.py check_pins
# requires, and refuses any other download URL before anything is built.
#
# 0.25.7 was prepared from a cask on the GitHub release URL: release.sh pinned version and
# sha256 but kept that URL, so the prepared manifest's cask could never pass check_pins and
# the Homebrew GitHub cutover was refused for that release.
#
# Hermetic, like test-release-entry-main-guard.sh: a throwaway repo holding this checkout's
# Scripts/, a bare local "origin", a temp HOME, and every side-effecting tool stubbed on PATH
# to log its name and fail. Admitted prepare runs are stopped at the later "a TandemClip
# built from this repo is running" guard (stubbed pgrep/ps), before any build. Step 4b,
# which runs after notarization, is cut out of release.sh by its markers and run alone.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
unset ALLOW_UNMERGED_RELEASE RELEASE_MAIN_GUARD_REMOTE RELEASE_MAIN_GUARD_BRANCH
unset IDENTITY NOTARY_PROFILE PUBLISH PREPARE_RELEASE RESUME_PREPARED_RELEASE \
      VERIFY_PREPARED_RELEASE_ONLY PUBLISH_DEST FORCE_REBUILD ALLOW_NO_SYMBOLS

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok    %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL  %s\n' "$1"; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/release-cask-url.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT INT TERM
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 HOME="$WORK/home"; mkdir -p "$HOME"
git config --global init.defaultBranch main
git config --global commit.gpgsign false

STUBS="$WORK/stubs"; mkdir -p "$STUBS"
SIDE="$WORK/side-effects.log"; REACHED="$WORK/reached.log"; : >"$SIDE"; : >"$REACHED"
for tool in ssh scp rsync curl xcrun notarytool codesign spctl hdiutil swift gh docker \
            ditto dwarfdump unzip stapler; do
  printf '#!/bin/sh\necho "%s $*" >>"%s"\nexit 1\n' "$tool" "$SIDE" >"$STUBS/$tool"
done
printf '#!/bin/sh\nexit 0\n' >"$STUBS/caffeinate"
printf '#!/bin/sh\necho "pgrep $*" >>"%s"\necho 4242\n' "$REACHED" >"$STUBS/pgrep"
printf '#!/bin/sh\necho "ps $*" >>"%s"\necho ./build/tandemclip\n' "$REACHED" >"$STUBS/ps"
chmod +x "$STUBS"/*
export PATH="$STUBS:$PATH"
export GK_BIN=/nonexistent GA_BIN=/nonexistent

# Written out by hand, not taken from release.sh: the URL forms the runbook names.
WEBSITE_URL='https://tandemclip.com/TandemClip_#{version.csv.first}_aarch64.dmg'
GITHUB_URL='https://github.com/anatoliv/tandemclip/releases/download/v#{version.csv.first}/TandemClip_#{version.csv.first}_aarch64.dmg'
DMG_SHA=23a2ec56b4805c7bb06d7e93d9b2a33fce46bbdb1721434483c9f4d94ede8c14

# A cask shaped like the shipped one, with the given download-url line(s).
cask_with() {  # <url line(s), each already indented> [version,build] [sha256]
  cat <<EOF
cask "tandemclip" do
  version "${2:-0.25.7,69}"
  sha256 "${3:-$DMG_SHA}"

$1
  name "TandemClip"
  desc "LAN-only clipboard sync for Macs"
  homepage "https://tandemclip.com/"

  livecheck do
    url "https://tandemclip.com/appcast.xml"
    strategy :sparkle
  end

  app "TandemClip.app"
end
EOF
}

git init -q --bare "$WORK/origin.git"
git clone -q "$WORK/origin.git" "$WORK/rel" 2>/dev/null
mkdir -p "$WORK/rel/Packaging" "$WORK/rel/Casks" "$WORK/rel/site"
cp -R "$ROOT/Scripts" "$WORK/rel/Scripts"
cp -R "$ROOT/.githooks" "$WORK/rel/.githooks"
cp "$ROOT/Packaging/Info.plist" "$WORK/rel/Packaging/Info.plist"
cask_with "  url \"$WEBSITE_URL\"" >"$WORK/rel/Casks/tandemclip.rb"
echo '<a href="TandemClip_0.25.7_aarch64.dmg">Download</a>' >"$WORK/rel/site/index.html"
git -C "$WORK/rel" add -A
git -C "$WORK/rel" commit -qm "fixture on main"
git -C "$WORK/rel" push -q origin HEAD:main
git -C "$WORK/rel" config core.hooksPath .githooks
CASK="$WORK/rel/Casks/tandemclip.rb"

prepare() {
  (cd "$WORK/rel" && IDENTITY="Developer ID Application: Test (TEAMID0000)" \
     NOTARY_PROFILE=test-profile PREPARE_RELEASE=1 PUBLISH=0 Scripts/release.sh) 2>&1
}
resume() {
  (cd "$WORK/rel" && PUBLISH=1 RESUME_PREPARED_RELEASE="$WORK/none.prepared.json" \
     CRASHBOX_ARTIFACT_RECEIPT_FILE="$WORK/none.receipt.json" \
     TANDEMCLIP_CRASHBOX_PROJECT_ID=00000000-0000-4000-8000-000000000000 \
     PUBLISH_DEST="$WORK/dest/" Scripts/release.sh) 2>&1
}
local_build() {
  (cd "$WORK/rel" && PUBLISH=0 PREPARE_RELEASE=0 Scripts/release.sh) 2>&1
}
reset_logs() { : >"$SIDE"; : >"$REACHED"; }
sha() { shasum -a 256 "$1" | awk '{print $1}'; }

# The release verifier's own pin check, run on the prepared cask committed as a release
# record: the manifest records these cask bytes, so check_pins must accept them.
pins_accept() {  # <cask file> [version] [build] [dmg sha256]
  local rec="$WORK/record.$RANDOM"
  mkdir -p "$rec/Casks" "$rec/site"
  cp "$1" "$rec/Casks/tandemclip.rb"
  cp "$WORK/rel/site/index.html" "$rec/site/index.html"
  git -C "$rec" init -q && git -C "$rec" add -A && git -C "$rec" commit -qm record
  python3 - "$ROOT/Scripts/github-release-asset.py" "$rec" "$(sha "$rec/Casks/tandemclip.rb")" \
    "$(sha "$rec/site/index.html")" "${4:-$DMG_SHA}" "${2:-0.25.7}" "${3:-69}" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("gra", sys.argv[1])
gra = importlib.util.module_from_spec(spec); spec.loader.exec_module(gra)
identity = {"version": sys.argv[6], "build": sys.argv[7], "sha256": sys.argv[5],
            "cask_sha256": sys.argv[3], "site_sha256": sys.argv[4]}
gra.check_pins(sys.argv[2], "HEAD", identity)
PY
}

# 1. The 0.25.7 shape. A GitHub-form cask is admitted before the build and not yet
#    rewritten, so the tree stays clean for the step 0d gate receipt.
cask_with "  url \"$GITHUB_URL\"" >"$CASK"; before="$(sha "$CASK")"
if pins_accept "$CASK" >/dev/null 2>&1; then
  bad "fixture: check_pins accepted the GitHub-form cask, so this test proves nothing"
fi
reset_logs; out="$(prepare)"; rc=$?
if [ "$rc" = 0 ]; then bad "GitHub-form prepare: exited 0 (expected the later repo-runner stop)"
elif ! grep -qF "built from this repo is running" <<<"$out"; then
  bad "GitHub-form prepare: did not reach the repo-runner check. Got: $(head -c 600 <<<"$out")"
elif [ -s "$SIDE" ]; then bad "GitHub-form prepare: side effect: $(cat "$SIDE")"
elif [ "$(sha "$CASK")" != "$before" ]; then bad "GitHub-form prepare: cask changed before the build"
else
  ok "a GitHub-form cask is admitted before the build and left unchanged until step 4b"
fi

# 1b. Release.sh's real step 4b, as a prepare runs it after notarization: the cask ends on
#     the website URL with the new pins and nothing else changed, and check_pins accepts it.
STEP4B="$WORK/step4b.sh"
awk '/^# 4b\./ { on = 1 } /^# 4c\./ { on = 0 } on' "$WORK/rel/Scripts/release.sh" >"$STEP4B"
NEW_SHA=0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0
step4b() {  # <PREPARE_RELEASE>
  (cd "$WORK/rel" && PREPARE_RELEASE="$1" VERSION=0.25.8 BUILD_NUM=70 SHA="$NEW_SHA" \
     bash -euo pipefail "$STEP4B") 2>&1
}
if ! grep -qF "Cask synced" "$STEP4B"; then bad "could not cut step 4b out of release.sh"; fi
cask_with "  url \"$GITHUB_URL\"" >"$CASK"
expected="$WORK/expected.rb"; cask_with "  url \"$WEBSITE_URL\"" "0.25.8,70" "$NEW_SHA" >"$expected"
out="$(step4b 1)"; rc=$?
if [ "$rc" != 0 ]; then bad "step 4b (prepare) failed: $(head -c 600 <<<"$out")"
elif ! cmp -s "$CASK" "$expected"; then
  bad "step 4b (prepare): cask is not the pinned website form. diff: $(diff "$expected" "$CASK" | head -c 600)"
elif ! err="$(pins_accept "$CASK" 0.25.8 70 "$NEW_SHA" 2>&1)"; then
  bad "step 4b (prepare): check_pins refused the prepared cask: $(tail -n 1 <<<"$err")"
else
  ok "step 4b of a prepare restores the website URL, pins the release, and passes check_pins"
fi
cask_with "  url \"$GITHUB_URL\"" >"$CASK"
expected_local="$WORK/expected-local.rb"; cask_with "  url \"$GITHUB_URL\"" "0.25.8,70" "$NEW_SHA" >"$expected_local"
out="$(step4b 0)"; rc=$?
if [ "$rc" != 0 ] || ! cmp -s "$CASK" "$expected_local"; then
  bad "step 4b of a local build changed more than the pins. Got: $(diff "$expected_local" "$CASK" | head -c 600)"
else ok "step 4b of a local build pins version and sha256 only"; fi

# 2. A website-form cask is left byte-for-byte alone.
cask_with "  url \"$WEBSITE_URL\"" >"$CASK"; before="$(sha "$CASK")"
reset_logs; out="$(prepare)"; rc=$?
if ! grep -qF "built from this repo is running" <<<"$out" || [ -s "$SIDE" ]; then
  bad "website-form prepare: not admitted cleanly. Got: $(head -c 600 <<<"$out")"
elif [ "$(sha "$CASK")" != "$before" ]; then bad "website-form prepare: cask bytes changed"
elif grep -qF "restored to the website form" <<<"$out"; then bad "website-form prepare: claimed a restore"
else ok "a website-form cask is admitted unchanged"; fi

# 3. Anything else is refused before the build, with the cask untouched.
refused_case() {  # <name> <url lines, or the literal MISSING>
  if [ "$2" = MISSING ]; then rm -f "$CASK"; else cask_with "$2" >"$CASK"; fi
  local before; before="$( [ -f "$CASK" ] && sha "$CASK" || echo missing)"
  reset_logs; local out rc; out="$(prepare)"; rc=$?
  local after; after="$( [ -f "$CASK" ] && sha "$CASK" || echo missing)"
  if [ "$rc" = 0 ]; then bad "$1: exited 0"
  elif ! grep -qF "Casks/tandemclip.rb must download from the website URL" <<<"$out"; then
    bad "$1: no cask refusal. Got: $(head -c 600 <<<"$out")"
  elif [ -s "$SIDE" ] || [ -s "$REACHED" ]; then bad "$1: ran past the cask check"
  elif [ "$before" != "$after" ]; then bad "$1: cask bytes changed on refusal"
  else ok "$1 is refused before the build"; fi
}
refused_case "a cask on another download host" '  url "https://example.invalid/TandemClip.dmg"'
refused_case "a GitHub URL for another repository" \
  "  url \"${GITHUB_URL/anatoliv\/tandemclip/someone/tandemclip}\""
refused_case "a GitHub URL for another version path" "  url \"${GITHUB_URL/\/v#/\/#}\""
refused_case "a cask with two download urls" "  url \"$WEBSITE_URL\"
  url \"$GITHUB_URL\""
refused_case "a GitHub-form url beside a changed livecheck" "  url \"$GITHUB_URL\"
  livecheck do
    url \"https://tandemclip.com/appcast.xml\"
    regex(/x/)
    strategy :sparkle
  end"
refused_case "a cask with no download url" ""
refused_case "a missing cask" MISSING

# 4. Only the prepare restores: a resume ships the cask its manifest fixed, and a local build
#    prepares nothing. Neither touches a GitHub-form cask at this step.
cask_with "  url \"$GITHUB_URL\"" >"$CASK"; before="$(sha "$CASK")"
reset_logs; out="$(resume)"; rc=$?
if [ "$(sha "$CASK")" != "$before" ] || grep -qF "restored to the website form" <<<"$out"; then
  bad "resume rewrote the cask"
elif ! grep -qF "prepared_" <<<"$out" || [ -s "$SIDE" ]; then
  bad "resume did not reach its manifest check cleanly. Got: $(head -c 600 <<<"$out")"
else ok "a resume does not rewrite the cask"; fi
reset_logs; out="$(local_build)"; rc=$?
if [ "$(sha "$CASK")" != "$before" ] || grep -qF "restored to the website form" <<<"$out"; then
  bad "a local build rewrote the cask"
elif ! grep -qF "built from this repo is running" <<<"$out" || [ -s "$SIDE" ]; then
  bad "a local build did not reach the repo-runner check cleanly. Got: $(head -c 600 <<<"$out")"
else ok "a local build does not rewrite the cask"; fi

echo "release.sh cask url: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
