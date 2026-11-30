#!/usr/bin/env bash
# ユニットテスト。Command Line Tools だけの環境では swift-testing のマクロプラグインの場所を明示する
# （Xcode を使っている環境・CI では不要なので付けない）。
set -euo pipefail
cd "$(dirname "$0")/.."
PLUGIN=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
if [ -d "$PLUGIN" ] && [[ "$DEV_DIR" == *CommandLineTools* ]]; then
  swift test -Xswiftc -plugin-path -Xswiftc "$PLUGIN" "$@"
else
  swift test "$@"
fi
