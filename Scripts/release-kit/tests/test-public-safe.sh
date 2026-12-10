#!/usr/bin/env bash
# test-public-safe.sh: the public-safe lint runs a publish script's own guard, extracted by its
# anchors, over a staged copy of what the mirror would receive: it refuses what the guard
# refuses with paths relative to the tree, honors the excludes and .gitignore, checks only a
# branch's own changes with --diff (untracked files included), and fails loudly (exit 2) when
# an anchor or a hook is missing. Planted trees and a planted publish script; nothing is
# published. RK_PUBLIC_SAFE_SUBJECT points at a mutated copy. About two seconds.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SUBJECT="${RK_PUBLIC_SAFE_SUBJECT:-$HERE/../lib/public-safe.sh}"
[ -f "$SUBJECT" ] || { echo "FAIL  no module at $SUBJECT"; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok    %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL  %s\n' "$1"; }

WORK="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/rk-public-safe.XXXXXX")" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT INT TERM
export SUBJECT

# A publish script in the shape the lint expects: an excludes list and a guard section,
# each between anchors. The forbidden word is assembled so this file never carries one.
word="private"; word="$word-hostname"
cat >"$WORK/publish.sh" <<PUB
#!/bin/bash
EXCLUDES=(
  --exclude=.git
  --exclude=docs/internal/
)
rsync -a "\${EXCLUDES[@]}" ./ "\$MIRROR/"
# Guard: begin
hits="\$(grep -rnE '$word-[0-9]+' "\$MIRROR" || true)"
if [ -n "\$hits" ]; then printf '%s\n' "\$hits" >&2; exit 1; fi
echo "guard clean"
# Guard: end
PUB

# The project's lint, as a project writes it: extract at the top, two hooks, one call.
cat >"$WORK/lint.sh" <<'LINT'
#!/bin/bash
set -euo pipefail
. "$SUBJECT"
RK_PUBLIC_SAFE_NAME="publish.sh"
EXCLUDES_BLOCK="$(rk_extract_block "$GUARD_SOURCE" '^EXCLUDES=[(]$' '^[)]$' 'the EXCLUDES list')"
GUARD_BLOCK="$(rk_extract_block "$GUARD_SOURCE" '^# Guard: begin$' '^# Guard: end$' 'the guard section')"
public_safe_stage() {
  eval "$EXCLUDES_BLOCK"
  /usr/bin/rsync -a "${EXCLUDES[@]}" "$1/" "$2/"
}
public_safe_guard() { local MIRROR="$1"; eval "$GUARD_BLOCK"; }
[ -z "${DROP_HOOK:-}" ] || unset -f "$DROP_HOOK"
rk_public_safe "$@"
LINT
chmod +x "$WORK/lint.sh"
export GUARD_SOURCE="$WORK/publish.sh"
mkdir -p "$WORK/tmp"
L() { TMPDIR="$WORK/tmp" "$WORK/lint.sh" "$@" 2>&1; }   # its own TMPDIR, to see what is left

T="$WORK/tree"
mkdir -p "$T/scripts" "$T/docs/internal" "$T/build"
git -C "$T" init -q; git -C "$T" config user.email t@example.invalid; git -C "$T" config user.name test
printf 'echo hello\n' >"$T/scripts/tool.sh"
printf 'build/\n' >"$T/.gitignore"
git -C "$T" add -A && git -C "$T" commit -qm base
BASE="$(git -C "$T" rev-parse HEAD)"

out="$(L --root "$T")"; rc=$?
[ "$rc" = 0 ] && grep -q "public mirror guard: clean (the whole tree)" <<<"$out" \
  && ok "a clean tree passes, so both blocks were found and ran" || bad "a clean tree did not pass. Got: $out"

# A module of the same name in the working directory is never imported: the module runs
# python3 -I. The planted unicodedata.py marks its import and stops.
mkdir -p "$WORK/planted"
printf 'import os\nopen(os.path.join(os.path.dirname(os.path.abspath(__file__)), "imported"), "w").close()\nraise SystemExit("planted module was imported")\n' >"$WORK/planted/unicodedata.py"
out="$(cd "$WORK/planted" && L --root "$T")"; rc=$?
[ "$rc" = 0 ] && grep -q "public mirror guard: clean (the whole tree)" <<<"$out" && [ ! -e "$WORK/planted/imported" ] \
  && ok "a unicodedata.py in the working directory is not imported" || bad "a planted unicodedata.py was imported (rc=$rc). Got: $out"

printf 'HOST=${HOST:-%s-01}\n' "$word" >"$T/scripts/probe.sh"
out="$(L --root "$T")"; rc=$?
[ "$rc" = 1 ] && grep -q "^scripts/probe.sh:1:" <<<"$out" \
  && grep -q "publish.sh would refuse the whole tree" <<<"$out" \
  && ok "a hit is refused with its path relative to the tree, naming the publish script" || bad "a hit was not refused as the guard would. Got: $out"
rm -f "$T/scripts/probe.sh"

printf 'notes %s-02\n' "$word" >"$T/docs/internal/notes.md"
printf 'cache %s-03\n' "$word" >"$T/build/out.txt"
out="$(L --root "$T")"; rc=$?
[ "$rc" = 0 ] && ok "the publish script's excludes and the tree's .gitignore both apply" || bad "an excluded or ignored file was scanned. Got: $out"
rm -f "$T/docs/internal/notes.md" "$T/build/out.txt"

printf 'old %s-04\n' "$word" >"$T/scripts/old.sh"
git -C "$T" add -A && git -C "$T" commit -qm "an old leak"
OLD="$(git -C "$T" rev-parse HEAD)"
printf 'echo fine\n' >"$T/scripts/new.sh"
out="$(L --root "$T" --diff "$OLD")"; rc=$?
tree_out="$(L --root "$T")"; tree_rc=$?
if [ "$rc" = 0 ] && grep -q "clean (files changed since $OLD)" <<<"$out" \
   && [ "$tree_rc" = 1 ] && grep -q "scripts/old.sh" <<<"$tree_out"; then
  ok "--diff checks only the branch's changes; the whole-tree run still sees the old one"
else
  bad "diff ($rc) or tree ($tree_rc) scope is wrong. Diff: $out Tree: $tree_out"
fi
printf 'echo %s-05\n' "$word" >"$T/scripts/new.sh"
out="$(L --root "$T" --diff "$BASE")"; rc=$?
[ "$rc" = 1 ] && grep -q "scripts/new.sh" <<<"$out" \
  && ok "--diff includes untracked and uncommitted changes" || bad "an untracked leak escaped --diff. Got: $out"
rm -f "$T/scripts/new.sh"

# Paths git would quote without -z (non-ASCII, a double quote): each must still be scanned,
# committed or untracked, in both scopes.
printf 'x %s-06\n' "$word" >"$T/docs/café.md"
printf 'x %s-07\n' "$word" >"$T/scripts/a\"b.sh"
git -C "$T" add -A && git -C "$T" commit -qm "quoted paths"
printf 'x %s-08\n' "$word" >"$T/docs/naïve notes.md"
out="$(L --root "$T")"; rc=$?
diff_out="$(L --root "$T" --diff "$OLD")"; diff_rc=$?
if [ "$rc" = 1 ] && [ "$diff_rc" = 1 ]; then
  missed=""
  for p in "docs/café.md" "scripts/a\"b.sh" "docs/naïve notes.md"; do
    grep -qF "$p:1:" <<<"$out" || missed="$missed tree:$p"
    grep -qF "$p:1:" <<<"$diff_out" || missed="$missed diff:$p"
  done
  [ -z "$missed" ] && ok "paths git would quote (non-ASCII, a double quote) are scanned in both scopes" \
    || bad "quoted paths dropped unscanned:$missed. Tree: $out Diff: $diff_out"
else
  bad "a leak under a quoted path was not refused (tree $rc, diff $diff_rc). Tree: $out Diff: $diff_out"
fi
git -C "$T" rm -q "docs/café.md" "scripts/a\"b.sh" && git -C "$T" commit -qm "drop quoted paths"
rm -f "$T/docs/naïve notes.md"

# A name stored decomposed (NFD) on disk. With core.precomposeunicode (git init's macOS
# default, set here so the case holds anywhere) git lists it composed (NFC), while the stage
# copies the bytes on disk; the filter must still keep the file and scan it.
git -C "$T" config core.precomposeunicode true
nfd="$(printf 'docs/cafe\314\201-nfd.md')"
printf 'x %s-09\n' "$word" >"$T/$nfd"
out="$(L --root "$T")"; rc=$?
diff_out="$(L --root "$T" --diff "$OLD")"; diff_rc=$?
if [ "$rc" = 1 ] && grep -q -- "-nfd.md:1:" <<<"$out" \
   && [ "$diff_rc" = 1 ] && grep -q -- "-nfd.md:1:" <<<"$diff_out"; then
  ok "a file whose name is decomposed (NFD) on disk is scanned in both scopes"
else
  bad "an NFD-named leak was dropped unscanned (tree $rc, diff $diff_rc). Tree: $out Diff: $diff_out"
fi
rm -f "$T/$nfd"

sed '/^# Guard: begin$/d' "$WORK/publish.sh" >"$WORK/renamed.sh"
out="$(GUARD_SOURCE="$WORK/renamed.sh" L --root "$T")"; rc=$?
[ "$rc" = 2 ] && grep -q "cannot find the guard section in $WORK/renamed.sh" <<<"$out" \
  && ok "a moved or renamed anchor fails with status 2 instead of passing" || bad "a missing anchor did not fail with 2. Got: $out"
sed '/^# Guard: end$/d' "$WORK/publish.sh" >"$WORK/unended.sh"
out="$(GUARD_SOURCE="$WORK/unended.sh" L --root "$T")"; rc=$?
[ "$rc" = 2 ] && ok "a block whose end anchor is gone fails with status 2" || bad "a missing end anchor did not fail with 2. Got: $out"
out="$(DROP_HOOK=public_safe_guard L --root "$T")"; rc=$?
[ "$rc" = 2 ] && grep -q "the project defines no public_safe_guard" <<<"$out" \
  && ok "a missing hook fails with status 2" || bad "a missing hook did not fail with 2. Got: $out"
out="$(L --bogus)"; rc=$?
[ "$rc" = 2 ] && grep -q "usage:" <<<"$out" && ok "an unknown option is a usage error" || bad "a bad option was accepted. Got: $out"
[ -z "$(ls -A "$WORK/tmp")" ] && ok "the staging copy is removed after every run" || bad "staging left behind: $(ls -A "$WORK/tmp")"

echo "public-safe: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
