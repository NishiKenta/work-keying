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
FINAL="build/${APP_NAME}.app"
# 別の場所で組み立て・署名・検証してから、最後に置き換える（途中で失敗しても、前の成果物・インストール済みのアプリを壊さない）
mkdir -p build
STAGE="$(mktemp -d "build/.staging.XXXXXX")"
OUT="$STAGE/${APP_NAME}.app"

# 置き換えは1つずつ（同時に走らせたビルド・インストールが互いの途中に割り込まない）。OS のファイルロックを使い、
# このスクリプトが終わると（中断・強制終了でも）OS が外す（scripts/lib/replace-lock.sh）
LOCK="build/.replace.flock"
HAVE_LOCK=0
. scripts/lib/replace-lock.sh
# 置き換えの途中（前のものを退避して、新しいものをまだ置いていない間）に中断されたら、退避したものを戻す
PENDING_DST=""
PENDING_OLD=""
cleanup() {
  if [ -n "$PENDING_DST" ] && [ ! -e "$PENDING_DST" ] && [ -e "$PENDING_OLD" ]; then
    mv "$PENDING_OLD" "$PENDING_DST" && echo "中断されたため、前のものに戻しました: $PENDING_DST" >&2
  fi
  rm -rf "$STAGE"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

acquire_lock() {
  acquire_replace_lock "$LOCK" 120 || return 1
  HAVE_LOCK=1
}

# 組み立て・検証済みの src で dst を置き換える。dst の隣に個別の名前で置いて検証し、ロックの中で
# 「dst を退避 → 新しいものを dst へ → 退避したものを消す」を行う（失敗・中断したら退避したものを戻す）
replace_app() {
  local src=$1 dst=$2 tmp old
  tmp="$(mktemp -d "$(dirname "$dst")/.$(basename "$dst").new.XXXXXX")"
  ditto "$src" "$tmp/$(basename "$dst")"
  codesign --verify --deep --strict "$tmp/$(basename "$dst")"
  [ "$HAVE_LOCK" = 1 ] || acquire_lock
  old="$(dirname "$dst")/.$(basename "$dst").old.$$.$RANDOM"
  PENDING_DST="$dst"
  PENDING_OLD="$old"
  if [ -e "$dst" ]; then mv "$dst" "$old"; fi
  # dst は今は無い（あれば mv がその中へ移してしまうので、無いことを確かめる）
  if [ -e "$dst" ] || ! mv "$tmp/$(basename "$dst")" "$dst"; then
    rm -rf "$tmp"
    echo "置き換えに失敗しました: $dst" >&2
    return 1 # cleanup が退避したものを戻す
  fi
  PENDING_DST=""
  PENDING_OLD=""
  rm -rf "$old" "$tmp"
}

swift build -c release --arch "$ARCH" --product WorkKeying
BIN="$(swift build -c release --arch "$ARCH" --show-bin-path)/WorkKeying"
BUILT_ARCHS="$(lipo -archs "$BIN")"
[ "$BUILT_ARCHS" = "$ARCH" ] || { echo "unexpected architectures: $BUILT_ARCHS (expected $ARCH)" >&2; exit 1; }

mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp "$BIN" "$OUT/Contents/MacOS/WorkKeying"
# アプリアイコン（scripts/build-icon.sh [png] で作る Resources/AppIcon.icns）を同梱し、CFBundleIconFile に設定する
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
codesign --verify --deep --strict "$OUT"
plutil -lint "$OUT/Contents/Info.plist" >/dev/null
replace_app "$OUT" "$FINAL"
echo "built: $(pwd)/$FINAL ($BUILT_ARCHS, $BUNDLE_ID)"

if [ "${1:-}" = "--install" ]; then
  mkdir -p "$HOME/Applications"
  replace_app "$FINAL" "$HOME/Applications/${APP_NAME}.app"
  echo "installed: $HOME/Applications/${APP_NAME}.app"
fi
