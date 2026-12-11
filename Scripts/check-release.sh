#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# --- The secret-scan pre-push hook is active ------------------------------------
# .githooks/pre-push only runs when core.hooksPath points at it, nothing in a clone
# sets that, and an unset hook fails silently. First, because it is a property of
# the checkout rather than of the release, and it costs nothing to learn.
Scripts/check-hooks-path.sh .

BUILD_NUM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Packaging/Info.plist)"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Packaging/Info.plist)"
APPCAST="dist/appcast.xml"
DMG="dist/TandemClip_${VERSION}_aarch64.dmg"

# --- Design-drift lint --------------------------------------------------------
# Views must draw from Tokens (docs/design/DESIGN_SYSTEM.md), not raw numbers.
# Enforced everywhere (picker included, as of §9's exception closing): no raw
# `cornerRadius: <n>` and no raw `.system(size: <n>` outside Theme.swift. The
# only allowance is SF-Rounded faces (keycaps / brand titles), which are a
# deliberate design choice, not a size literal to tokenize.
RADIUS_DRIFT="$(grep -rnE 'cornerRadius: [0-9]' Sources/tandemclip --include='*.swift' \
    | grep -v 'Theme.swift' || true)"
FONT_DRIFT="$(grep -rnE '\.system\(size: [0-9]' Sources/tandemclip --include='*.swift' \
    | grep -vE 'Theme\.swift|design: \.rounded' || true)"
if [[ -n "$RADIUS_DRIFT" || -n "$FONT_DRIFT" ]]; then
    echo "error: design-drift — raw style values in view code (use Tokens; see docs/design/DESIGN_SYSTEM.md §9):" >&2
    [[ -n "$RADIUS_DRIFT" ]] && printf '%s\n' "$RADIUS_DRIFT" >&2
    [[ -n "$FONT_DRIFT" ]] && printf '%s\n' "$FONT_DRIFT" >&2
    exit 1
fi

# --- The build number must actually increase ----------------------------------
# Sparkle decides whether an update exists by comparing sparkle:version — the
# BUILD number — and ignores shortVersionString entirely. So two releases that
# share a build number are invisible to each other: no update is offered, no
# error is shown, and the appcast looks perfectly correct. Every other check in
# this file compares the release against *itself* and cannot see it. This one
# compares it against the last release that actually shipped.
#
# "The last release that shipped" is read from tags, so first check the tags are
# complete (release kit rk_require_live_tag). The committed cask pins
# the release users are on; if that version has no tag, this guard would compare
# against an older one and pass a build number that is not really new. 0.25.1 and
# 0.25.3 both shipped untagged and sat that way for a week.
CASK_VERSION="$(sed -nE 's/^[[:space:]]*version "([^",]+).*/\1/p' Casks/tandemclip.rb 2>/dev/null | head -1)"
. Scripts/release-kit/lib/tags.sh
rk_require_live_tag "$CASK_VERSION" "$VERSION" . || exit 1
PREV_TAG="$(git tag --list 'v*' --sort=-v:refname 2>/dev/null | grep -v "^v${VERSION}\$" | head -1 || true)"
if [[ -n "$PREV_TAG" ]]; then
    PREV_PLIST="$(mktemp -t tandemclip-prevplist)"
    if git show "$PREV_TAG:Packaging/Info.plist" > "$PREV_PLIST" 2>/dev/null; then
        PREV_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PREV_PLIST" 2>/dev/null || true)"
    fi
    rm -f "$PREV_PLIST"
    case "${PREV_BUILD:-x}" in
        (*[!0-9]*|'') : ;;   # unreadable or pre-dates the field — nothing to compare
        (*)
            if [[ "$BUILD_NUM" -le "$PREV_BUILD" ]]; then
                echo "error: build $BUILD_NUM is not greater than $PREV_BUILD (shipped in $PREV_TAG)." >&2
                echo "       Sparkle compares sparkle:version, so this release would never be" >&2
                echo "       offered to anyone running $PREV_TAG. Bump CFBundleVersion in" >&2
                echo "       Packaging/Info.plist." >&2
                exit 1
            fi
            ;;
    esac
fi

# --- CHANGELOG ----------------------------------------------------------------
# The changelog is a version-pinned surface like the cask and the landing page,
# and it rots the same way — silently, because nothing compares it to the release
# being built. A release with no entry is a release nobody can find out about:
# the DMG ships, Sparkle offers it, and the only human-readable record of what
# changed skips a version. Cheap to check, so check it.
CHANGELOG="CHANGELOG.md"
if [[ -f "$CHANGELOG" ]]; then
    if ! grep -qE "(^|[^0-9.])${VERSION//./\\.}([^0-9.]|\$)" "$CHANGELOG"; then
        echo "error: $CHANGELOG has no entry for $VERSION." >&2
        echo "       Add one before releasing — users and the site read this, and a" >&2
        echo "       silent release is indistinguishable from one that never shipped." >&2
        exit 1
    fi
fi

# Everything above needs no build artifacts, so release.sh runs this file once in
# PREFLIGHT_ONLY mode *before* the build — a stale changelog or a non-increasing
# build number should cost one second, not a full build plus notarization (~10
# minutes) before anyone finds out. The checks below compare against the built
# DMG and can only run afterwards. One file, one source of truth, two moments.
if [[ "${PREFLIGHT_ONLY:-}" == "1" ]]; then
    PREFLIGHT_START_HEAD="$(git rev-parse HEAD 2>/dev/null || true)"
    PYTHONDONTWRITEBYTECODE=1 python3 Scripts/test-crashbox-artifact-receipt.py
    # The private repository has every private-only test; only the public mirror (which
    # lacks the symbol upload script) may skip one. One that went missing is a failure.
    missing_private() {
        [[ -f Scripts/upload-dsym.sh ]] || return 0
        echo "error: $1 is missing; the gate will not skip it." >&2
        exit 1
    }
    if [[ -f Scripts/test-upload-dsym.py ]]; then
        PYTHONDONTWRITEBYTECODE=1 python3 Scripts/test-upload-dsym.py
    else missing_private test-upload-dsym.py; fi
    PYTHONDONTWRITEBYTECODE=1 python3 Scripts/test-prepared-release.py
    PYTHONDONTWRITEBYTECODE=1 python3 Scripts/test-reporting-disabled-rollback.py
    PYTHONDONTWRITEBYTECODE=1 python3 Scripts/test-push-guard.py
    # Private-only tests: the public mirror leaves these files out (they name host
    # internals, or the mirror tooling itself), so a public checkout skips them. Every
    # other line here runs unconditionally, and the mirror build refuses a snapshot in
    # which an unconditional line names a file that did not ship.
    if [[ -f Scripts/test-crashbox-rollout-proof.py ]]; then
        PYTHONDONTWRITEBYTECODE=1 python3 Scripts/test-crashbox-rollout-proof.py
    else missing_private test-crashbox-rollout-proof.py; fi
    if [[ -f Scripts/test-publish-repo.py ]]; then
        PYTHONDONTWRITEBYTECODE=1 python3 Scripts/test-publish-repo.py
    else missing_private test-publish-repo.py; fi
    if [[ -f Scripts/lint-public-safe.sh ]]; then
        if git rev-parse --verify -q origin/main >/dev/null 2>&1; then
            bash Scripts/lint-public-safe.sh --diff origin/main
        else
            bash Scripts/lint-public-safe.sh
        fi
    else missing_private lint-public-safe.sh; fi
    if [[ -f Scripts/test-release-adoption.sh ]]; then
        bash Scripts/test-release-adoption.sh
    else missing_private test-release-adoption.sh; fi
    bash Scripts/test-release-entry-main-guard.sh
    bash Scripts/test-release-cask-url.sh
    PYTHONDONTWRITEBYTECODE=1 python3 Scripts/test-github-release-asset.py
    PYTHONDONTWRITEBYTECODE=1 python3 Scripts/test-site-csp.py
    PYTHONDONTWRITEBYTECODE=1 python3 Scripts/test-package-dsym.py
    PYTHONDONTWRITEBYTECODE=1 python3 Scripts/test-dsym-source-proof.py
    # The untracked private backup script: a branch only behind the remote is covered,
    # not a failure. Skips itself where that script is absent.
    if [[ -f Scripts/test-backup-repo.sh ]]; then bash Scripts/test-backup-repo.sh
    else missing_private test-backup-repo.sh; fi
    # The release kit: its pin (the vendored copy is exactly the version it claims) and
    # every kit test, run on these exact bytes. Seconds.
    bash Scripts/release-kit/check.sh
    # The app's own suite. Its output goes to a log so a failure is readable.
    SWIFT_TEST_LOG="$(mktemp -t tandemclip-swift-test)"
    if ! swift test --build-system native >"$SWIFT_TEST_LOG" 2>&1; then
        grep -E 'error:|Executed ' "$SWIFT_TEST_LOG" | tail -40 >&2 || true
        echo "error: swift test failed (log: $SWIFT_TEST_LOG)" >&2
        exit 1
    fi
    # The last summary line is the total; zero tests run is not a pass.
    SWIFT_TESTS="$(grep -oE 'Executed [0-9]+ tests?, with .*failures?' "$SWIFT_TEST_LOG" | tail -1 || true)"
    if ! [[ "$SWIFT_TESTS" =~ ^Executed\ [1-9] ]]; then
        echo "error: swift test ran no tests (log: $SWIFT_TEST_LOG)" >&2
        exit 1
    fi
    rm -f "$SWIFT_TEST_LOG"
    echo "swift test: $SWIFT_TESTS"
    # Record a reusable gate receipt on a clean tree whose HEAD did not move during the gate.
    if [[ "${TANDEMCLIP_SKIP_GATE_RECEIPT:-0}" != "1" && -x Scripts/gate-receipt.sh ]] \
       && [[ -n "$PREFLIGHT_START_HEAD" && "$(git rev-parse HEAD 2>/dev/null || true)" == "$PREFLIGHT_START_HEAD" ]] \
       && [[ -z "$(git status --porcelain --untracked-files=normal 2>/dev/null || echo dirty)" ]]; then
        Scripts/gate-receipt.sh write . --clean "${CLEAN:-0}" --count "preflight=ok" --count "swift=$SWIFT_TESTS" || true
    fi
    echo "preflight ok: $VERSION ($BUILD_NUM) — push hook, changelog, build number, design tokens, tests"
    exit 0
fi

if [[ ! -f "$DMG" ]]; then
    echo "error: missing release DMG: $DMG" >&2
    exit 1
fi

if [[ ! -f "$APPCAST" ]]; then
    echo "error: missing appcast: $APPCAST" >&2
    exit 1
fi

# --- The shipped bundle must carry its own source revision --------------------
# Every other check in this file compares one *claim about* the release against
# another (appcast vs plist, cask vs DMG). None of them can say which commit the
# binary came from, because until 0.25.0 nothing in the artifact recorded it —
# the tag was the only answer, and a tag is a label attached beside a release,
# not a property of its bytes. Anyone holding the DMG could not check it.
# make-app.sh now bakes the revision in; this verifies it survived to the
# artifact and still matches the tree being released, so the gate fails here
# rather than the fact being discovered from a crash report months later.
APP_BUNDLE="build/TandemClip.app"
if [[ -d "$APP_BUNDLE" ]]; then
    BAKED_COMMIT="$(/usr/libexec/PlistBuddy -c 'Print :TandemClipSourceCommit' \
        "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null | tr -d '[:space:]' || true)"
    if ! [[ "$BAKED_COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
        echo "error: $APP_BUNDLE carries no usable source identity" >&2
        echo "       (TandemClipSourceCommit = '${BAKED_COMMIT:-missing}', want 40 lowercase hex)." >&2
        echo "       A released build must be mappable back to the revision it came from." >&2
        exit 1
    fi
    HEAD_COMMIT="$(git rev-parse HEAD 2>/dev/null || true)"
    if [[ -n "$HEAD_COMMIT" && "$BAKED_COMMIT" != "$HEAD_COMMIT" ]]; then
        echo "error: $APP_BUNDLE was built from a different revision than HEAD." >&2
        echo "       bundle: $BAKED_COMMIT" >&2
        echo "       HEAD  : $HEAD_COMMIT" >&2
        echo "       Rebuild, or the tag will not describe what shipped." >&2
        exit 1
    fi
    echo "source identity ok: $BAKED_COMMIT"
    # The test hooks are DEBUG-only; a release binary that still names one honors it.
    APP_BINARY="$APP_BUNDLE/Contents/MacOS/tandemclip"
    [[ -f "$APP_BINARY" ]] || { echo "error: no binary at $APP_BINARY" >&2; exit 1; }
    HOOKS="$(strings - "$APP_BINARY" \
        | grep -oE 'TANDEMCLIP_TEST_(PULL|REKEY|WAKE|PICKER)' | sort -u | tr '\n' ' ' || true)"
    if [[ -n "$HOOKS" ]]; then
        echo "error: $APP_BUNDLE still contains debug test hooks: $HOOKS" >&2
        exit 1
    fi
fi

APPCAST_BUILD="$(perl -0ne 'if (/<sparkle:version>(\d+)<\/sparkle:version>/) { print $1; exit }' "$APPCAST")"
APPCAST_VERSION="$(perl -0ne 'if (/<sparkle:shortVersionString>([^<]+)<\/sparkle:shortVersionString>/) { print $1; exit }' "$APPCAST")"

if [[ "$APPCAST_BUILD" != "$BUILD_NUM" ]]; then
    echo "error: appcast latest build (${APPCAST_BUILD:-missing}) is not the bundle build $BUILD_NUM" >&2
    exit 1
fi

if [[ "$APPCAST_VERSION" != "$VERSION" ]]; then
    echo "error: appcast latest version (${APPCAST_VERSION:-missing}) does not match bundle version $VERSION" >&2
    exit 1
fi

# --- Version-pinned surfaces --------------------------------------------------
# Every one of these has gone stale in practice, silently, because nothing
# compared them to the release being built:
#   * the cask pinned an old version/sha256  -> `brew install` 404s
#   * the cask pinned "X" not "X,BUILD"      -> `brew audit` fails, autobump breaks
#   * the site source sat 2 releases behind  -> deploying it DOWNGRADES the page
# They are all mechanically checkable, so check them rather than remembering.

CASK="Casks/tandemclip.rb"
if [[ -f "$CASK" ]]; then
    CASK_VERSION="$(sed -nE 's/^  version "([^"]+)".*/\1/p' "$CASK" | head -1)"
    CASK_SHA="$(sed -nE 's/^  sha256 "([0-9a-f]{64})".*/\1/p' "$CASK" | head -1)"
    WANT_VERSION="${VERSION},${BUILD_NUM}"
    if [[ "$CASK_VERSION" != "$WANT_VERSION" ]]; then
        echo "error: cask version '$CASK_VERSION' != '$WANT_VERSION'." >&2
        echo "       The appcast carries both shortVersionString and version, so Homebrew's" >&2
        echo "       Sparkle livecheck reports them joined; pin '<short>,<build>'." >&2
        exit 1
    fi
    DMG_SHA="$(shasum -a 256 "$DMG" | awk '{print $1}')"
    if [[ "$CASK_SHA" != "$DMG_SHA" ]]; then
        echo "error: cask sha256 does not match $DMG" >&2
        echo "       cask: ${CASK_SHA:-missing}" >&2
        echo "       dmg : $DMG_SHA" >&2
        exit 1
    fi
    if ! grep -q 'brew trust' README.md 2>/dev/null; then
        echo "error: README install steps omit 'brew trust' — Homebrew 6+ refuses" >&2
        echo "       third-party taps without it, so the instructions do not work." >&2
        exit 1
    fi
fi

# The landing page is a version-pinned surface like the cask, so a missing one is
# an ERROR rather than a skip. It was `web/site/index.html` until 2026-09-06: a
# gitignored path (web/ holds deploy infra kept out of public history) that did not
# exist, so this check silently passed for every release while the live page sat on
# 0.24.1 through the whole of 0.24.2. A guard aimed at an absent file is
# indistinguishable from a guard that passes, which is the worse of the two.
SITE_SRC="site/index.html"
if [[ ! -f "$SITE_SRC" ]]; then
    echo "error: missing $SITE_SRC — the landing page is version-pinned and must be" >&2
    echo "       in the repo, or release.sh cannot sync its download links." >&2
    exit 1
fi
if [[ -f "$SITE_SRC" ]]; then
    SITE_STALE="$(grep -oE 'TandemClip_[0-9]+\.[0-9]+\.[0-9]+_aarch64\.dmg|Version [0-9]+\.[0-9]+\.[0-9]+' "$SITE_SRC" \
        | grep -v "$VERSION" | sort -u || true)"
    if [[ -n "$SITE_STALE" ]]; then
        echo "error: $SITE_SRC still references versions other than $VERSION:" >&2
        printf '       %s\n' $SITE_STALE >&2
        echo "       release.sh syncs this in step 4c, before this gate runs. Reaching here means
       the sync did not happen or did not cover this string." >&2
        exit 1
    fi
fi

echo "release metadata ok: $VERSION ($BUILD_NUM)"
echo "  cask + site + README install steps all match this release"
