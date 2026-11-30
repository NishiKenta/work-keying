#!/usr/bin/env bash
# Work Keying.app を CLI だけでビルドする（Xcode 不要・CommandLineTools で可）。
#   scripts/build-app.sh            # release ビルド → build/Work Keying.app
#   scripts/build-app.sh --install  # さらに ~/Applications へコピー
#
# 対象は Apple Silicon（arm64）だけ。arm64 を指定してビルドし、できた実行ファイルが arm64 だけであることを確かめる。
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="Work Keying"
BUNDLE_ID="io.github.nishikenta.workkeying"
ARCH="arm64"
VERSION="$(cat VERSION 2>/dev/null || echo 0.1.0)"
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
OUT="build/${APP_NAME}.app"

swift build -c release --arch "$ARCH" --product WorkKeying
BIN="$(swift build -c release --arch "$ARCH" --show-bin-path)/WorkKeying"
BUILT_ARCHS="$(lipo -archs "$BIN")"
[ "$BUILT_ARCHS" = "$ARCH" ] || { echo "unexpected architectures: $BUILT_ARCHS (expected $ARCH)" >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp "$BIN" "$OUT/Contents/MacOS/WorkKeying"
ICON_KEY=""
if [ -f Resources/AppIcon.icns ]; then
  cp Resources/AppIcon.icns "$OUT/Contents/Resources/AppIcon.icns"
  ICON_KEY="<key>CFBundleIconFile</key><string>AppIcon</string>"
fi

cat > "$OUT/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleExecutable</key><string>WorkKeying</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
  ${ICON_KEY}
  <key>CFBundleDevelopmentRegion</key><string>ja</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSArchitecturePriority</key><array><string>${ARCH}</string></array>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PLIST

# ad-hoc 署名（識別子を固定して、アクセシビリティ許可の対象を安定させる）
codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$OUT" >/dev/null
echo "built: $(pwd)/$OUT ($BUILT_ARCHS, $BUNDLE_ID)"

if [ "${1:-}" = "--install" ]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/${APP_NAME}.app"
  cp -R "$OUT" "$HOME/Applications/"
  echo "installed: $HOME/Applications/${APP_NAME}.app"
fi
