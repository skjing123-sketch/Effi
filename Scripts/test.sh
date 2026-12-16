#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
scratch="${EFFI_BUILD_PATH:-$HOME/Library/Caches/kr.effi.mac/build-$(pwd | cksum | cut -d ' ' -f1)}"
swift test --scratch-path "$scratch" -j 3 "$@"
