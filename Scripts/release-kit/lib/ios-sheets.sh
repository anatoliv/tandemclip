#!/usr/bin/env bash
# ios-sheets.sh: catch iOS/Shared SwiftUI .sheet() stacking and detent-dismiss desync bugs at merge.
# Part of the release kit; implements the iOS sheet presentation standard.
#
#   rk_ios_sheets check [--root DIR] [--observer-name NAME] [PATH ...]
#       Lint Swift files under PATH... (or auto-discovered iOS/Shared roots under DIR/PWD).
#       Enforces three structural rules:
#         1. No single modifier chain attaches two or more sibling `.sheet(...)` modifiers.
#         2. No `ViewModifier` attaches `.sheet(...)` directly to `content` outside `.background`.
#         3. Every `.sheet(...)` configuring `.presentationDetents(...)` passes `onDismiss:` and
#            embeds `SheetDismissObserver` (or --observer-name) in its body.
#       Exit 0 clean, 1 findings found, 2 usage error or no Swift files discovered.
#
#   rk_ios_sheets print-observer
#       Print the canonical SwiftUI/UIKit `SheetDismissObserver` helper to stdout.
#
# Executable directly or sourced (`rk_ios_sheets ...`).
# Configuration: RK_IOS_SHEETS_OBSERVER (default: SheetDismissObserver).

rk_ios_sheets() (
  set -euo pipefail
  local cmd="${1:-}"
  case "$cmd" in
    check)
      shift
      local root="" observer="${RK_IOS_SHEETS_OBSERVER:-SheetDismissObserver}"
      local -a paths=()
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --root)
            [ "$#" -ge 2 ] || { echo "ios-sheets: --root requires a directory" >&2; exit 2; }
            root="$2"; shift 2 ;;
          --observer-name)
            [ "$#" -ge 2 ] || { echo "ios-sheets: --observer-name requires a name" >&2; exit 2; }
            observer="$2"; shift 2 ;;
          -h|--help)
            echo "usage: ios-sheets.sh check [--root DIR] [--observer-name NAME] [PATH ...]" >&2
            echo "       ios-sheets.sh print-observer" >&2
            exit 0 ;;
          --)
            shift
            while [ "$#" -gt 0 ]; do paths+=("$1"); shift; done ;;
          -*)
            echo "ios-sheets: unknown option $1" >&2; exit 2 ;;
          *)
            paths+=("$1"); shift ;;
        esac
      done
      if [ -n "$root" ]; then
        [ -d "$root" ] || { echo "ios-sheets: --root directory not found: $root" >&2; exit 2; }
        root="$(cd "$root" && pwd)"
      else
        root="$(pwd)"
      fi
      RK_IOS_SHEETS_ROOT="$root" RK_IOS_SHEETS_OBSERVER="$observer" \
        python3 -I - "${paths[@]+"${paths[@]}"}" <<'PY'
from __future__ import annotations

import glob
import os
import re
import sys

SKIP_DIR_NAMES = {
    ".git",
    ".build",
    "build",
    "dist",
    "DerivedData",
    "Pods",
    "node_modules",
    "Tests",
    "UITests",
    "scripts",
    "Scripts",
    "openapitools",
}


def should_skip_dir(name: str) -> bool:
    if name in SKIP_DIR_NAMES:
        return True
    if name.endswith(("Tests", "UITests", ".xcodeproj", ".xcworkspace")):
        return True
    return False


def strip_comments_and_strings(source: str) -> str:
    """Replace comments and string contents with spaces/newlines, preserving line numbers."""
    out: list[str] = []
    i = 0
    n = len(source)
    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if ch == "/" and nxt == "*":
            depth = 1
            out.append("  ")
            i += 2
            while i < n and depth > 0:
                if source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                    depth += 1
                    out.append("  ")
                    i += 2
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    depth -= 1
                    out.append("  ")
                    i += 2
                else:
                    out.append("\n" if source[i] == "\n" else " ")
                    i += 1
            continue
        if source[i:i + 3] == '"""':
            out.append('"""')
            i += 3
            while i < n:
                if source[i:i + 3] == '"""':
                    out.append('"""')
                    i += 3
                    break
                if source[i] == "\\" and i + 1 < n:
                    out.append(" " if source[i + 1] != "\n" else " \n")
                    i += 2
                    continue
                out.append("\n" if source[i] == "\n" else " ")
                i += 1
            continue
        if ch == '"':
            out.append('"')
            i += 1
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    out.append("  ")
                    i += 2
                    continue
                if source[i] == '"':
                    out.append('"')
                    i += 1
                    break
                if source[i] == "\n":
                    out.append("\n")
                    i += 1
                    break
                out.append(" ")
                i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def find_matching(text: str, start: int, open_ch: str, close_ch: str) -> int:
    depth = 0
    for idx in range(start, len(text)):
        ch = text[idx]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return idx
    return -1


def line_of(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def find_viewmodifier_body_ranges(clean: str) -> list[tuple[int, int]]:
    ranges: list[tuple[int, int]] = []
    for m in re.finditer(r"\b(?:struct|class)\s+[A-Za-z_][A-Za-z0-9_]*[^{]*\bViewModifier\b[^{]*\{", clean):
        type_open = m.end() - 1
        type_close = find_matching(clean, type_open, "{", "}")
        if type_close < 0:
            continue
        segment = clean[type_open:type_close + 1]
        for bm in re.finditer(r"\bfunc\s+body\s*\([^)]*content[^)]*\)[^{]*\{", segment):
            body_open = type_open + bm.end() - 1
            body_close = find_matching(clean, body_open, "{", "}")
            if body_close >= 0:
                ranges.append((body_open, body_close))
    return ranges


def find_background_closure_ranges(clean: str) -> list[tuple[int, int]]:
    ranges: list[tuple[int, int]] = []
    for m in re.finditer(r"\.background\b", clean):
        i = m.end()
        n = len(clean)
        while i < n and clean[i].isspace():
            i += 1
        if i < n and clean[i] == "(":
            close_p = find_matching(clean, i, "(", ")")
            if close_p < 0:
                continue
            ranges.append((i, close_p))
            i = close_p + 1
            while i < n and clean[i].isspace():
                i += 1
        if i < n and clean[i] == "{":
            close_b = find_matching(clean, i, "{", "}")
            if close_b >= 0:
                ranges.append((i, close_b))
    return ranges


def lint_file(path: str, display_path: str, observer_name: str) -> list[str]:
    try:
        raw = open(path, "r", encoding="utf-8").read()
    except OSError as exc:
        return [f"{display_path}:0: unreadable file: {exc}"]

    clean = strip_comments_and_strings(raw)
    violations: list[str] = []

    vm_bodies = find_viewmodifier_body_ranges(clean)
    bg_ranges = find_background_closure_ranges(clean)

    n = len(clean)
    block_stack: list[list] = [[-1, []]]
    paren_depth = 0
    line_start = True

    i = 0
    while i < n:
        ch = clean[i]
        if ch == "\n":
            line_start = True
            i += 1
            continue
        if ch in " \t\r":
            i += 1
            continue

        if paren_depth == 0:
            if ch == "{":
                block_stack.append([i, []])
                line_start = True
                i += 1
                continue
            if ch == "}":
                if len(block_stack) > 1:
                    block_stack.pop()
                line_start = False
                i += 1
                continue

        if ch == "(":
            paren_depth += 1
            line_start = False
            i += 1
            continue
        if ch == ")":
            paren_depth = max(0, paren_depth - 1)
            line_start = False
            i += 1
            continue

        if line_start and paren_depth == 0:
            if ch != "." and ch != "#":
                block_stack[-1][1] = []
            line_start = False

        if ch == "." and clean[i:i + 7] == ".sheet(" and (i == 0 or clean[i - 1] != "."):
            sheet_line = line_of(clean, i)
            args_open = i + 6
            args_close = find_matching(clean, args_open, "(", ")")
            if args_close < 0:
                i += 7
                continue
            args_text = clean[args_open:args_close + 1]

            j = args_close + 1
            while j < n and clean[j].isspace():
                j += 1
            body_text = ""
            if j < n and clean[j] == "{":
                body_close = find_matching(clean, j, "{", "}")
                if body_close >= 0:
                    body_text = clean[j:body_close + 1]

            # Rule 1: stacked sibling `.sheet(` on the same modifier chain
            if paren_depth == 0:
                chain_sheets = block_stack[-1][1]
                chain_sheets.append(sheet_line)
                if len(chain_sheets) == 2:
                    violations.append(
                        f"{display_path}:{sheet_line}: stacked sibling .sheet() on the same view "
                        f"(first at line {chain_sheets[0]}); consolidate into one .sheet(item:) "
                        f"enum or isolate each sheet in .background {{ Color.clear ... }}"
                    )
                elif len(chain_sheets) > 2:
                    violations.append(
                        f"{display_path}:{sheet_line}: stacked sibling .sheet() on the same view "
                        f"(first at line {chain_sheets[0]})"
                    )

            # Rule 2: ViewModifier direct `.sheet(` outside `.background`
            in_vm_body = any(b_open < i < b_close for b_open, b_close in vm_bodies)
            if in_vm_body:
                in_bg = any(bg_open < i < bg_close for bg_open, bg_close in bg_ranges)
                if not in_bg:
                    violations.append(
                        f"{display_path}:{sheet_line}: ViewModifier attaches .sheet() directly to content; "
                        f"wrap it in .background {{ Color.clear ... }} so stacked presenters do not collide"
                    )

            # Rule 3: `.presentationDetents(` sheet must include `onDismiss:` and observer
            if ".presentationDetents(" in body_text:
                missing: list[str] = []
                if not re.search(r"\bonDismiss\s*:", args_text):
                    missing.append("onDismiss:")
                if observer_name not in body_text:
                    missing.append(observer_name)
                if missing:
                    violations.append(
                        f"{display_path}:{sheet_line}: .sheet() with .presentationDetents() is missing "
                        f"{' and '.join(missing)} (tap-outside dismissal can desync SwiftUI state)"
                    )

            paren_depth += 1
            i = args_open + 1
            continue

        i += 1

    return violations


def discover_ios_roots(root: str) -> list[str]:
    """Discover conventional iOS and shared Swift source directories under root."""
    candidates: list[str] = []

    def add_if_dir(rel: str) -> bool:
        p = os.path.join(root, rel)
        if os.path.isdir(p):
            candidates.append(p)
            return True
        return False

    found_ios = False
    if os.path.isdir(os.path.join(root, "ios")):
        sub_found = False
        for rel in ("ios/Sources", "ios/Shared"):
            if add_if_dir(rel):
                sub_found = True
        if not sub_found:
            candidates.append(os.path.join(root, "ios"))
        found_ios = True

    if os.path.isdir(os.path.join(root, "apps/ios")):
        sub_found = False
        for rel in ("apps/ios/Sources", "apps/ios/Shared"):
            if add_if_dir(rel):
                sub_found = True
        if not sub_found:
            candidates.append(os.path.join(root, "apps/ios"))
        elif any(
            os.path.isdir(os.path.join(root, "apps/ios", d))
            and d not in ("Sources", "Shared")
            and not should_skip_dir(d)
            for d in os.listdir(os.path.join(root, "apps/ios"))
        ):
            # Also include sibling app target dirs (e.g. apps/ios/<AppName>) when only Shared matched.
            if not os.path.isdir(os.path.join(root, "apps/ios/Sources")):
                candidates.append(os.path.join(root, "apps/ios"))
        found_ios = True

    for pattern in ("apps/*-ios/Sources", "apps/*-ios/Shared"):
        for match in sorted(glob.glob(os.path.join(root, pattern))):
            if os.path.isdir(match):
                candidates.append(match)
                found_ios = True

    for rel in ("apple/iOS", "apple/Shared"):
        if add_if_dir(rel):
            found_ios = True

    if found_ios:
        add_if_dir("Shared")

    # Deduplicate while preserving order and avoiding parent+child double walks.
    unique: list[str] = []
    for p in candidates:
        real = os.path.realpath(p)
        if real not in unique:
            unique.append(real)
    pruned: list[str] = []
    for p in unique:
        if any(p != other and p.startswith(other + os.sep) for other in unique):
            continue
        pruned.append(p)
    return pruned


def collect_swift_files(roots: list[str], auto_discovered: bool) -> list[str]:
    files: set[str] = set()
    for r in roots:
        if os.path.isfile(r) and r.endswith(".swift"):
            files.add(os.path.realpath(r))
            continue
        if not os.path.isdir(r):
            continue
        for dirpath, dirnames, filenames in os.walk(r):
            if auto_discovered:
                dirnames[:] = sorted(d for d in dirnames if not should_skip_dir(d))
            else:
                dirnames[:] = sorted(d for d in dirnames if d not in (".git", ".build", "DerivedData"))
            for name in sorted(filenames):
                if name.endswith(".swift"):
                    files.add(os.path.realpath(os.path.join(dirpath, name)))
    return sorted(files)


def main(argv: list[str]) -> int:
    root = os.path.realpath(os.environ["RK_IOS_SHEETS_ROOT"])
    observer_name = os.environ.get("RK_IOS_SHEETS_OBSERVER") or "SheetDismissObserver"
    explicit = argv[1:]
    if explicit:
        roots = [p if os.path.isabs(p) else os.path.join(root, p) for p in explicit]
        auto_discovered = False
    else:
        roots = discover_ios_roots(root)
        auto_discovered = True

    files = collect_swift_files(roots, auto_discovered=auto_discovered)
    if not files:
        if explicit:
            print(f"ios-sheets: no Swift files found under: {', '.join(explicit)}", file=sys.stderr)
        else:
            print(f"ios-sheets: no iOS Swift source directories found under: {root}", file=sys.stderr)
        return 2

    violations: list[str] = []
    for path in files:
        try:
            rel = os.path.relpath(path, root)
            display = rel if not rel.startswith("..") else path
        except ValueError:
            display = path
        violations.extend(lint_file(path, display, observer_name))

    if violations:
        for v in violations:
            print(v)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
PY
      ;;

    print-observer)
      cat <<'SWIFT'
import SwiftUI
#if canImport(UIKit)
import UIKit

/// Detects actual UIKit modal dismissal (`isBeingDismissed` or detached `presentingViewController`)
/// so tap-outside or swipe dismissal of a detent sheet always clears SwiftUI presentation state,
/// while presenting a child sheet leaves the parent presentation state untouched.
struct SheetDismissObserver: UIViewControllerRepresentable {
    let onDismiss: @MainActor () -> Void

    func makeUIViewController(context: Context) -> ObserverController {
        ObserverController(onDismiss: onDismiss)
    }

    func updateUIViewController(_ controller: ObserverController, context: Context) {
        controller.onDismiss = onDismiss
    }

    final class ObserverController: UIViewController {
        var onDismiss: @MainActor () -> Void

        init(onDismiss: @escaping @MainActor () -> Void) {
            self.onDismiss = onDismiss
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func loadView() {
            let view = UIView()
            view.isUserInteractionEnabled = false
            self.view = view
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            var modal: UIViewController = self
            while let parent = modal.parent { modal = parent }
            if modal.isBeingDismissed || modal.presentingViewController == nil {
                onDismiss()
            }
        }
    }
}
#endif
SWIFT
      ;;

    *)
      echo "usage: ios-sheets.sh check [--root DIR] [--observer-name NAME] [PATH ...]" >&2
      echo "       ios-sheets.sh print-observer" >&2
      exit 2
      ;;
  esac
)

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  rk_ios_sheets "$@"
fi
