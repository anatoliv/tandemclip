#!/usr/bin/env bash
# test-ios-sheets.sh: the iOS SwiftUI sheet lint catches stacked sibling .sheet() chains,
# ViewModifier direct .sheet() attachments outside .background, and .presentationDetents()
# sheets missing onDismiss: or SheetDismissObserver; ignores comments/strings; auto-discovers
# conventional iOS roots; fails closed (exit 2) when no Swift files exist; and print-observer
# emits the canonical SheetDismissObserver helper. Planted trees only.
# RK_IOS_SHEETS_SUBJECT points at a mutated copy. About one second.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SUBJECT="${RK_IOS_SHEETS_SUBJECT:-$HERE/../lib/ios-sheets.sh}"
[ -f "$SUBJECT" ] || { echo "FAIL  no module at $SUBJECT"; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok    %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL  %s\n' "$1"; }

WORK="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/rk-ios-sheets.XXXXXX")" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT INT TERM

run_mod() { bash "$SUBJECT" "$@" 2>&1; }

# 1. Clean isolated sheets + synced detent sheet + comments/strings mentioning .sheet() pass
mkdir -p "$WORK/clean/ios/Sources" "$WORK/clean/Shared"
cat >"$WORK/clean/ios/Sources/Good.swift" <<'SWIFT'
import SwiftUI

struct GoodPresenter: ViewModifier {
    @Binding var showFirst: Bool
    @Binding var showSecond: Bool

    func body(content: Content) -> some View {
        // .sheet(isPresented: $commentedOut) { EmptyView() }
        /* .sheet(isPresented: $blockCommented) { EmptyView() } */
        let doc = ".sheet(isPresented: $inString) { Text(\"\").presentationDetents([.medium]) }"
        _ = doc
        content
            .background {
                Color.clear
                    .sheet(isPresented: $showFirst, onDismiss: { showFirst = false }) {
                        Text("First")
                            .background { SheetDismissObserver { showFirst = false } }
                            .presentationDetents([.medium])
                    }
            }
            .background {
                Color.clear
                    .sheet(isPresented: $showSecond) {
                        Text("Second")
                    }
            }
    }
}
SWIFT
out="$(run_mod check --root "$WORK/clean")"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] \
  && ok "clean isolated presenters, synced detent sheets, and comments/strings pass" \
  || bad "clean tree failed (rc=$rc): $out"

# 2. Stacked sibling .sheet() modifiers on the same view are refused
mkdir -p "$WORK/stacked"
cat >"$WORK/stacked/Stacked.swift" <<'SWIFT'
import SwiftUI

struct StackedView: View {
    @State var a = false
    @State var b = false
    var body: some View {
        Text("Root")
            .sheet(isPresented: $a) { Text("A") }
            .sheet(isPresented: $b) { Text("B") }
    }
}
SWIFT
out="$(run_mod check "$WORK/stacked")"; rc=$?
[ "$rc" = 1 ] && grep -q "stacked sibling .sheet()" <<<"$out" \
  && ok "stacked sibling .sheet() on one view chain is refused" \
  || bad "stacked sibling .sheet() was not refused (rc=$rc): $out"

# 3. ViewModifier attaching .sheet() directly to content (single-line and multiline) is refused
mkdir -p "$WORK/vm-single" "$WORK/vm-multi"
cat >"$WORK/vm-single/Direct.swift" <<'SWIFT'
import SwiftUI

struct DirectModifier: ViewModifier {
    @Binding var open: Bool
    func body(content: Content) -> some View {
        content.sheet(isPresented: $open) { Text("Hi") }
    }
}
SWIFT
out="$(run_mod check "$WORK/vm-single")"; rc=$?
[ "$rc" = 1 ] && grep -q "ViewModifier attaches .sheet() directly to content" <<<"$out" \
  && ok "single-line content.sheet() inside ViewModifier is refused" \
  || bad "single-line ViewModifier.sheet() was not refused (rc=$rc): $out"

cat >"$WORK/vm-multi/DirectMulti.swift" <<'SWIFT'
import SwiftUI

struct DirectMultiModifier: ViewModifier {
    @Binding var open: Bool
    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $open) {
                Text("Hi")
            }
    }
}
SWIFT
out="$(run_mod check "$WORK/vm-multi")"; rc=$?
[ "$rc" = 1 ] && grep -q "ViewModifier attaches .sheet() directly to content" <<<"$out" \
  && ok "multiline ViewModifier attaching .sheet() directly to content is refused" \
  || bad "multiline ViewModifier.sheet() was not refused (rc=$rc): $out"

# 4. .presentationDetents() missing onDismiss: is refused
mkdir -p "$WORK/detent-no-ondismiss"
cat >"$WORK/detent-no-ondismiss/Detent.swift" <<'SWIFT'
import SwiftUI

struct DetentView: View {
    @State var open = false
    var body: some View {
        Text("Root")
            .sheet(isPresented: $open) {
                Text("Sheet")
                    .background { SheetDismissObserver { open = false } }
                    .presentationDetents([.medium])
            }
    }
}
SWIFT
out="$(run_mod check "$WORK/detent-no-ondismiss")"; rc=$?
[ "$rc" = 1 ] && grep -q "missing onDismiss:" <<<"$out" \
  && ok ".presentationDetents() missing onDismiss: is refused" \
  || bad "detent missing onDismiss: was not refused (rc=$rc): $out"

# 5. .presentationDetents() missing SheetDismissObserver is refused
mkdir -p "$WORK/detent-no-observer"
cat >"$WORK/detent-no-observer/Detent.swift" <<'SWIFT'
import SwiftUI

struct DetentView: View {
    @State var open = false
    var body: some View {
        Text("Root")
            .sheet(isPresented: $open, onDismiss: { open = false }) {
                Text("Sheet")
                    .presentationDetents([.fraction(0.6), .large])
            }
    }
}
SWIFT
out="$(run_mod check "$WORK/detent-no-observer")"; rc=$?
[ "$rc" = 1 ] && grep -q "missing SheetDismissObserver" <<<"$out" \
  && ok ".presentationDetents() missing SheetDismissObserver is refused" \
  || bad "detent missing SheetDismissObserver was not refused (rc=$rc): $out"

# 6. Auto-discovery finds apps/ios + apple/iOS + apps/*-ios/Sources and skips Tests dirs
mkdir -p "$WORK/layout-apps/apps/ios/MyApp" "$WORK/layout-apps/apps/ios/MyAppTests"
cat >"$WORK/layout-apps/apps/ios/MyApp/Clean.swift" <<'SWIFT'
import SwiftUI
struct CleanView: View { var body: some View { Text("ok") } }
SWIFT
cat >"$WORK/layout-apps/apps/ios/MyAppTests/IgnoredTest.swift" <<'SWIFT'
import SwiftUI
struct TestFixture: View {
    @State var a = false; @State var b = false
    var body: some View { Text("x").sheet(isPresented: $a) { Text("a") }.sheet(isPresented: $b) { Text("b") } }
}
SWIFT
out="$(run_mod check --root "$WORK/layout-apps")"; rc=$?
[ "$rc" = 0 ] && ok "auto-discovery scans apps/ios app targets and skips *Tests directories" \
  || bad "auto-discovery apps/ios failed (rc=$rc): $out"

mkdir -p "$WORK/layout-apple/apple/iOS"
cat >"$WORK/layout-apple/apple/iOS/Bad.swift" <<'SWIFT'
import SwiftUI
struct BadView: View {
    @State var a = false; @State var b = false
    var body: some View {
        Text("x")
            .sheet(isPresented: $a) { Text("a") }
            .sheet(isPresented: $b) { Text("b") }
    }
}
SWIFT
out="$(run_mod check --root "$WORK/layout-apple")"; rc=$?
[ "$rc" = 1 ] && grep -q "^apple/iOS/Bad.swift:" <<<"$out" \
  && ok "auto-discovery finds apple/iOS and reports paths relative to root" \
  || bad "auto-discovery apple/iOS failed (rc=$rc): $out"

# 7. Fail closed (exit 2) when explicit path or auto-discovered root has no Swift files
mkdir -p "$WORK/empty"
out="$(run_mod check "$WORK/empty")"; rc=$?
[ "$rc" = 2 ] && grep -q "no Swift files found" <<<"$out" \
  && ok "explicit path with no Swift files fails closed with status 2" \
  || bad "explicit empty dir did not fail with 2 (rc=$rc): $out"

out="$(run_mod check --root "$WORK/empty")"; rc=$?
[ "$rc" = 2 ] && grep -q "no iOS Swift source directories found" <<<"$out" \
  && ok "auto-discovery with no iOS roots fails closed with status 2" \
  || bad "empty auto-discovery did not fail with 2 (rc=$rc): $out"

# 8. Custom --observer-name is respected
mkdir -p "$WORK/custom-obs"
cat >"$WORK/custom-obs/Custom.swift" <<'SWIFT'
import SwiftUI
struct CustomView: View {
    @State var open = false
    var body: some View {
        Text("Root")
            .sheet(isPresented: $open, onDismiss: { open = false }) {
                Text("Sheet")
                    .background { MyCustomDismissWatcher { open = false } }
                    .presentationDetents([.medium])
            }
    }
}
SWIFT
out="$(run_mod check --observer-name MyCustomDismissWatcher "$WORK/custom-obs")"; rc=$?
[ "$rc" = 0 ] && ok "--observer-name accepts a project-specific observer symbol" \
  || bad "--observer-name failed (rc=$rc): $out"

# 9. print-observer outputs the canonical SwiftUI/UIKit SheetDismissObserver
out="$(run_mod print-observer)"; rc=$?
[ "$rc" = 0 ] && grep -q "struct SheetDismissObserver: UIViewControllerRepresentable" <<<"$out" \
  && grep -q "modal.isBeingDismissed || modal.presentingViewController == nil" <<<"$out" \
  && ok "print-observer outputs the canonical SheetDismissObserver helper" \
  || bad "print-observer output unexpected (rc=$rc): $out"

# 10. Unknown subcommand or flag exits 2
out="$(run_mod bogus)"; rc=$?
[ "$rc" = 2 ] && grep -q "usage:" <<<"$out" \
  && ok "an unknown subcommand is a usage error (status 2)" \
  || bad "unknown subcommand was accepted (rc=$rc): $out"

# 11. A module of the same name in the working directory is never imported: the module runs
# python3 -I. Here the working directory is the scanned root, as with no --root, and its
# glob.py marks its import and stops.
printf 'import os\nopen(os.path.join(os.path.dirname(os.path.abspath(__file__)), "imported"), "w").close()\nraise SystemExit("planted module was imported")\n' >"$WORK/clean/glob.py"
out="$(cd "$WORK/clean" && run_mod check)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && [ ! -e "$WORK/clean/imported" ] \
  && ok "a glob.py in the working directory is not imported" \
  || bad "a planted glob.py was imported (rc=$rc): $out"
rm -f "$WORK/clean/glob.py"

echo "ios-sheets: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
