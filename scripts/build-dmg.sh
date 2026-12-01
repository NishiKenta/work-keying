#!/usr/bin/env bash
# 配布用 DMG を作る（Xcode 不要）。
#   scripts/build-dmg.sh          # → dist/WorkKeying-v<VERSION>.dmg と .sha256
#
# 1. scripts/build-app.sh で release ビルド・ad-hoc 署名した build/Work Keying.app を作る
# 2. 署名を検証する（codesign --verify --deep --strict）
# 3. Work Keying.app と /Applications へのリンクを入れた DMG（UDZO・読み取り専用）を作る
# 4. DMG を検証し、読み取り専用でマウントして中身と署名をもう一度確かめる
# 5. SHA256 チェックサムを書く
#
# 対象は Apple Silicon（arm64）だけ（build-app.sh が arm64 でビルドし、ここでも DMG の中身が arm64 だけであることを確かめる）。
# Apple Developer ID では署名・公証していない（ad-hoc 署名）。初回起動の手順は README を参照。
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="Work Keying"
VERSION="$(tr -d '[:space:]' < VERSION)"
DIST="dist"
DMG="${DIST}/WorkKeying-v${VERSION}.dmg"
APP="build/${APP_NAME}.app"

scripts/build-app.sh
codesign --verify --deep --strict --verbose=2 "$APP"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
BUILT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
[ "$BUILT_VERSION" = "$VERSION" ] || { echo "version mismatch: app=$BUILT_VERSION VERSION=$VERSION" >&2; exit 1; }
# アプリアイコンを同梱していること（Resources/AppIcon.icns → Info.plist の CFBundleIconFile）
[ -f "$APP/Contents/Resources/AppIcon.icns" ] || { echo "AppIcon.icns missing in app (scripts/build-icon.sh で作成)" >&2; exit 1; }
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$APP/Contents/Info.plist")" = "AppIcon" ] || { echo "CFBundleIconFile missing" >&2; exit 1; }

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/work-keying-dmg.XXXXXX")"
MOUNT="$(mktemp -d "${TMPDIR:-/tmp}/work-keying-mnt.XXXXXX")"
cleanup() {
  hdiutil detach "$MOUNT" -quiet >/dev/null 2>&1 || true
  rm -rf "$STAGE"
  rmdir "$MOUNT" 2>/dev/null || true
}
trap cleanup EXIT

# ditto で拡張属性・署名を保ったままコピーする
ditto "$APP" "$STAGE/${APP_NAME}.app"
ln -s /Applications "$STAGE/Applications"

mkdir -p "$DIST"
rm -f "$DMG" "$DMG.sha256"
hdiutil create -volname "${APP_NAME} ${VERSION}" -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$DMG" >/dev/null
hdiutil verify "$DMG" >/dev/null

# マウントして中身と署名を確かめる（読み取り専用・Finder に出さない）
hdiutil attach "$DMG" -readonly -nobrowse -noautoopen -mountpoint "$MOUNT" -quiet
[ -d "$MOUNT/${APP_NAME}.app" ] || { echo "app missing in dmg" >&2; exit 1; }
[ "$(readlink "$MOUNT/Applications")" = "/Applications" ] || { echo "Applications link missing in dmg" >&2; exit 1; }
codesign --verify --deep --strict "$MOUNT/${APP_NAME}.app"
DMG_ARCHS="$(lipo -archs "$MOUNT/${APP_NAME}.app/Contents/MacOS/WorkKeying")"
[ "$DMG_ARCHS" = "arm64" ] || { echo "unexpected architectures in dmg: $DMG_ARCHS (expected arm64)" >&2; exit 1; }
ENTRIES="$(ls -A "$MOUNT" | grep -v -E '^\.(fseventsd|Trashes|DS_Store)$' | sort | tr '\n' ' ')"
[ "$ENTRIES" = "Applications ${APP_NAME}.app " ] || { echo "unexpected dmg contents: $ENTRIES" >&2; exit 1; }
hdiutil detach "$MOUNT" -quiet

(cd "$DIST" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "dmg: $(pwd)/$DMG"
cat "$DMG.sha256"
