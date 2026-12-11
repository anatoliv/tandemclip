#!/usr/bin/env bash
#
# Gate receipts for TandemClip: run the full preflight/test gate once per commit
# and let release steps reuse the verified result.
#
#   Scripts/gate-receipt.sh write REPO [--clean 0|1] [--count KEY=TEXT ...] [--skips LIST]
#   Scripts/gate-receipt.sh check REPO [--require-clean] [--needs STAGE,STAGE]
#
# Wraps Scripts/release-kit/lib/gate-receipt.sh with TandemClip's settings:
#   * gate script:      Scripts/check-release.sh
#   * toolchain:        swift --version
#   * ignored configs:  Packaging/crashbox-dsn.local (recorded by presence and SHA-256 only)
#   * release checkout: ${TANDEMCLIP_RELEASE_CHECKOUT:-/private/tmp/tandemclip-rel}
#                       (TANDEMCLIP_GATE_RECEIPT_ANY_CHECKOUT=1 accepts any clean checkout)
#   * store:            ${TANDEMCLIP_GATE_RECEIPT_DIR:-~/Library/Caches/TandemClip/gate-receipts}
set -euo pipefail

RK_GATE_ENV=TANDEMCLIP_GATE_RECEIPT
RK_GATE_DEFAULT_DIR="$HOME/Library/Caches/TandemClip/gate-receipts"
RK_GATE_SCRIPT=Scripts/check-release.sh
RK_GATE_TOOL_CMD="swift --version | head -1"
RK_GATE_TOOL_LABEL="Swift"
RK_GATE_CONFIGS="Packaging/crashbox-dsn.local"
RK_GATE_RELEASE_CHECKOUTS="mac-release=${TANDEMCLIP_RELEASE_CHECKOUT:-/private/tmp/tandemclip-rel}"
RK_GATE_COUNT_LABELS="preflight=Preflight swift=Tests"

# shellcheck source=Scripts/release-kit/lib/gate-receipt.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/release-kit/lib/gate-receipt.sh"

rk_gate_receipt "$@"
