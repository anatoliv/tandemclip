#!/usr/bin/env bash
#
# TandemClip named native-resource locks: wraps Scripts/release-kit/lib/native-lock.sh
# with TandemClip's own lock path and environment knob names.
#
#   mac-app-host    defaults to ${TANDEMCLIP_GATE_LOCK:-/tmp/tandemclip-gate.lock};
#                   other locks live under $NATIVE_LOCK_DIR (default /tmp/native-locks,
#                   or beside TANDEMCLIP_GATE_LOCK when that is set).
#   Knobs:          TANDEMCLIP_GATE_LOCK_WAIT (default 3600; 0 refuses immediately),
#                   TANDEMCLIP_GATE_LOCK_PRIORITY (=release registers release intent),
#                   TANDEMCLIP_GATE_LOCK_ACTIVE_OWNER_PID (child inheritance),
#                   TANDEMCLIP_GATE_LOCK_TEST_BARRIER (test synchronization).
#
# Source this file from bash, then call native_lock_acquire, native_lock_release,
# native_lock_release_all, native_lock_inherit, or native_lock_derived_name.

NATIVE_LOCK_ENV=TANDEMCLIP_GATE_LOCK
NATIVE_LOCK_HOST_VAR=TANDEMCLIP_GATE_LOCK
NATIVE_LOCK_HOST_DEFAULT=/tmp/tandemclip-gate.lock
NATIVE_LOCK_PROJECT=TandemClip

# shellcheck source=Scripts/release-kit/lib/native-lock.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/release-kit/lib/native-lock.sh"
