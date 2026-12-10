#!/usr/bin/env bash
#
# Is this Mac ready to release TandemClip? One read-only list before anything starts.
#
#   Scripts/release-ready.sh
#
# Wraps Scripts/release-kit/lib/ready.sh. Reads every precondition it can without changing
# anything and prints ok, WARN, or FAIL per item; exits 1 on any FAIL. Never prints a
# secret value, never reads credential file contents, and never takes or signals a lock.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"

# shellcheck source=Scripts/native-lock.sh
. "$ROOT/Scripts/native-lock.sh"
# shellcheck source=Scripts/release-kit/lib/ready.sh
. "$ROOT/Scripts/release-kit/lib/ready.sh"

ready_source() {
  rk_ready_tree "$ROOT"
  rk_ready_on_main "$ROOT"
  if "$ROOT/Scripts/check-hooks-path.sh" "$ROOT" >/dev/null 2>&1; then
    rk_ready_ok "hooks: core.hooksPath points at .githooks"
  else
    rk_ready_fail "hooks: core.hooksPath does not point at .githooks (run git config core.hooksPath .githooks)"
  fi
  local receipt public canonical
  if receipt="$("$ROOT/Scripts/gate-receipt.sh" check "$ROOT" --needs preflight 2>&1)"; then
    rk_ready_ok "gate: $receipt"
  else
    rk_ready_warn "gate: ${receipt#gate receipt not used: }. Run PREFLIGHT_ONLY=1 Scripts/check-release.sh in the release checkout"
  fi
  if [ -x "$ROOT/Scripts/lint-public-safe.sh" ]; then
    if public="$("$ROOT/Scripts/lint-public-safe.sh" --root "$ROOT" 2>&1)"; then
      rk_ready_ok "public mirror: public-safe guard passes on the whole tree"
    else
      rk_ready_fail "public mirror: public-safe guard would refuse this tree:"
      local hits
      hits="$(printf '%s\n' "$public" | grep -E '^[[:space:]]*[^ ]+:[0-9?]+$' | head -10 || true)"
      if [ -n "$hits" ]; then
        printf '%s\n' "$hits" | sed 's/^/          /'
      else
        printf '%s\n' "$public" | head -10 | sed 's/^/          /'
      fi
    fi
  fi
  if bash "$ROOT/Scripts/release-kit/lib/pin.sh" "$ROOT/Scripts/release-kit" >/dev/null 2>&1; then
    rk_ready_ok "release kit: $(head -1 "$ROOT/Scripts/release-kit/VERSION") matches its pin"
  else
    rk_ready_fail "release kit: Scripts/release-kit does not match its pin"
  fi
  canonical="${TANDEMCLIP_NATIVE_LOCK_CANONICAL:-$HOME/Projects/_method/tools/native-lock.sh}"
  if [ ! -f "$canonical" ]; then
    rk_ready_warn "native-lock: no shared copy at $canonical; vendored kit module is the only copy here"
  elif cmp -s "$canonical" "$ROOT/Scripts/release-kit/lib/native-lock.sh"; then
    rk_ready_ok "native-lock: vendored kit module is byte-identical to shared copy ($(shasum -a 256 "$canonical" | cut -c1-12))"
  else
    rk_ready_warn "native-lock: vendored kit module differs from shared copy at $canonical"
  fi
}

ready_credentials() {   # paths, owners, and modes only — never reads file contents
  local dsn_file="${TANDEMCLIP_CRASHBOX_CONFIG_FILE:-$ROOT/Packaging/crashbox-dsn.local}"
  local dsn_dir dsn_name ids cred_dir cred_name
  dsn_dir="$(dirname "$dsn_file")"
  dsn_name="$(basename "$dsn_file")"
  if [ -f "$dsn_file" ]; then
    rk_ready_credential_file "$dsn_dir" "$dsn_name"
  else
    rk_ready_fail "credentials: $dsn_file is missing (required for distributable signed builds)"
  fi
  if [ -n "${CRASHBOX_ARTIFACT_CREDENTIAL_FILE:-}" ]; then
    cred_dir="$(dirname "$CRASHBOX_ARTIFACT_CREDENTIAL_FILE")"
    cred_name="$(basename "$CRASHBOX_ARTIFACT_CREDENTIAL_FILE")"
    rk_ready_credential_dir "$cred_dir"
    rk_ready_credential_file "$cred_dir" "$cred_name"
  else
    rk_ready_warn "credentials: CRASHBOX_ARTIFACT_CREDENTIAL_FILE not set (needed when uploading dSYMs)"
  fi
  ids="$(security find-identity -v -p codesigning 2>/dev/null | grep -c 'Developer ID Application' || true)"
  if [ "${ids:-0}" -gt 0 ]; then
    rk_ready_ok "signing: $ids Developer ID Application identity(ies) in the keychain"
  else
    rk_ready_fail "signing: no Developer ID Application identity in the keychain"
  fi
}

ready_tools() {
  local swift_ver gk_bin ga_bin
  swift_ver="$(swift --version 2>/dev/null | head -1 || true)"
  if [ -n "$swift_ver" ]; then
    rk_ready_ok "swift: $swift_ver"
  else
    rk_ready_fail "swift: swift --version failed"
  fi
  if xcrun notarytool --version >/dev/null 2>&1; then
    rk_ready_ok "notarytool: available"
  else
    rk_ready_fail "notarytool: xcrun notarytool unavailable"
  fi
  local spm_bin="$ROOT/.build/artifacts/sparkle/Sparkle/bin"
  gk_bin="${GK_BIN:-}"
  ga_bin="${GA_BIN:-}"
  if [ -z "$gk_bin" ] && [ -x "$spm_bin/generate_keys" ]; then gk_bin="$spm_bin/generate_keys"; fi
  if [ -z "$ga_bin" ] && [ -x "$spm_bin/generate_appcast" ]; then ga_bin="$spm_bin/generate_appcast"; fi
  if [ -z "$gk_bin" ]; then
    gk_bin="$(find "$HOME/Library/Developer/Xcode/DerivedData" "$HOME/Library/Caches/org.swift.swiftpm" "$ROOT/.build" -maxdepth 7 -type f -name generate_keys -path '*Sparkle*' 2>/dev/null | head -1 || true)"
  fi
  if [ -z "$ga_bin" ]; then
    ga_bin="$(find "$HOME/Library/Developer/Xcode/DerivedData" "$HOME/Library/Caches/org.swift.swiftpm" "$ROOT/.build" -maxdepth 7 -type f -name generate_appcast -path '*Sparkle*' 2>/dev/null | head -1 || true)"
  fi
  if [ -n "$gk_bin" ] && [ -x "$gk_bin" ] && [ -n "$ga_bin" ] && [ -x "$ga_bin" ]; then
    rk_ready_ok "sparkle: generate_keys and generate_appcast available"
  else
    rk_ready_fail "sparkle: generate_keys or generate_appcast missing (resolve SwiftPM packages first)"
  fi
}

ready_resources() {   # read-only lock inspection
  rk_ready_native_locks
}

ready_owner_app() {
  local pid exe repo_runners="" installed_running=""
  for pid in $(pgrep -x tandemclip 2>/dev/null || true); do
    exe="$(ps -p "$pid" -o comm= 2>/dev/null || true)"
    [ -z "$exe" ] && continue
    case "$exe" in
      /Applications/TandemClip.app/*) installed_running="$pid" ;;
      *) repo_runners+="$pid($exe) " ;;
    esac
  done
  if [ -n "$repo_runners" ]; then
    rk_ready_fail "owner's TandemClip: non-/Applications copy running ($repo_runners); quit it before packaging"
  elif [ -n "$installed_running" ]; then
    rk_ready_ok "owner's TandemClip: /Applications copy running (pid $installed_running; safe during packaging)"
  else
    rk_ready_ok "owner's TandemClip: not running"
  fi
}

rk_ready_run "TandemClip release readiness" "Proceed with PREPARE_RELEASE=1 PUBLISH=0 on its deployment card." \
  ready_source ready_credentials ready_tools ready_resources ready_owner_app
