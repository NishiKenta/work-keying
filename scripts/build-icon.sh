#!/usr/bin/env bash
# アプリアイコン Resources/AppIcon.icns を作る（Xcode 不要。sips と iconutil を使う）。
#   scripts/build-icon.sh              # 暫定のアイコン（ダークガラス×キーキャップ）をスクリプトで描いて作る
#   scripts/build-icon.sh design.png   # デザイナーの PNG（1024×1024・正方形）から作る
# 作った後に scripts/build-app.sh（または build-dmg.sh）でビルドし直すと、アプリに反映される
# （build-app.sh が Resources/AppIcon.icns を同梱し、Info.plist の CFBundleIconFile に設定する）。
#
# - 元の PNG はそのまま使わず、作業用の場所で各サイズに変換し、メタデータ（テキスト・EXIF・時刻）を取り除いてから icns にする
# - 作った icns を作業用の場所で展開して確かめて（10 サイズ・メタデータなし）から、最後に Resources/AppIcon.icns を置き換える
#   （途中で失敗しても、今の AppIcon.icns は変わらない）
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="Resources/AppIcon.icns"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/work-keying-icon.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# メタデータ（PNG の tEXt/iTXt/zTXt/eXIf/tIME）を取り除く・残っていないか確かめる。
#   png_meta strip|check FILE.png...   PNG ファイル
#   png_meta strip-icns|check-icns FILE.icns   icns の中の PNG（iconutil は icns にするときに EXIF を付けるので、作った後に取り除く。
#                                              確かめるときは icns を直接読む。iconutil で展開すると EXIF が付け直されるため）
png_meta() {
  python3 - "$@" <<'PY'
import struct, sys, zlib
META = {b"tEXt", b"iTXt", b"zTXt", b"eXIf", b"tIME"}
SIG = b"\x89PNG\r\n\x1a\n"

def parts(data, where):
    if data[:8] != SIG:
        sys.exit(f"not a PNG: {where}")
    i, out = 8, []
    while i < len(data):
        (n,) = struct.unpack(">I", data[i:i + 4])
        if struct.unpack(">I", data[i + 8 + n:i + 12 + n])[0] != zlib.crc32(data[i + 4:i + 8 + n]) & 0xFFFFFFFF:
            sys.exit(f"broken PNG: {where}")
        out.append((data[i + 4:i + 8], data[i:i + 12 + n]))
        i += 12 + n
    return out

def strip(data, where):
    return SIG + b"".join(raw for k, raw in parts(data, where) if k not in META)

def meta(data, where):
    return [k.decode() for k, _ in parts(data, where) if k in META]

def icns_entries(data, where):
    if data[:4] != b"icns" or struct.unpack(">I", data[4:8])[0] != len(data):
        sys.exit(f"not an icns: {where}")
    i, out = 8, []
    while i < len(data):
        (n,) = struct.unpack(">I", data[i + 4:i + 8])
        if n < 8 or i + n > len(data):
            sys.exit(f"broken icns: {where}")
        out.append((data[i:i + 4], data[i + 8:i + n]))
        i += n
    return out

mode, files = sys.argv[1], sys.argv[2:]
bad = 0
for path in files:
    data = open(path, "rb").read()
    if mode in ("strip", "check"):
        if mode == "strip":
            open(path, "wb").write(strip(data, path))
        elif meta(data, path):
            print(f"metadata left in {path}: {meta(data, path)}", file=sys.stderr); bad = 1
    else:
        entries = icns_entries(data, path)
        images = [(t, b) for t, b in entries if t != b"info"]
        if mode == "strip-icns":
            body = b"".join(t + struct.pack(">I", len(b2) + 8) + b2
                            for t, b2 in ((t, strip(b, path) if b[:8] == SIG else b) for t, b in entries))
            open(path, "wb").write(b"icns" + struct.pack(">I", len(body) + 8) + body)
        else:
            if len(images) != 10:
                print(f"icns has {len(images)} images (expected 10): {path}", file=sys.stderr); bad = 1
            for t, b in images:
                if b[:8] == SIG and meta(b, path):
                    print(f"metadata left in {path} {t.decode()}: {meta(b, path)}", file=sys.stderr); bad = 1
sys.exit(bad)
PY
}

SRC="$WORK/source.png"
if [ -z "${1:-}" ]; then
  swift scripts/icon/make-icon.swift "$SRC"
else
  [ -f "$1" ] || { echo "PNG が見つかりません: $1" >&2; exit 1; }
  cp "$1" "$SRC"
fi

# 形式と大きさを確かめる（PNG・正方形・1024 以上）
FORMAT="$(sips -g format "$SRC" | awk '/format:/ {print $2}')"
W="$(sips -g pixelWidth "$SRC" | awk '/pixelWidth:/ {print $2}')"
H="$(sips -g pixelHeight "$SRC" | awk '/pixelHeight:/ {print $2}')"
[ "$FORMAT" = "png" ] || { echo "PNG ではありません（${FORMAT}）" >&2; exit 1; }
[ "$W" = "$H" ] || { echo "正方形ではありません（${W}×${H}）。1024×1024 の PNG を指定してください" >&2; exit 1; }
[ "$W" -ge 1024 ] || { echo "小さすぎます（${W}×${H}）。1024×1024 の PNG を指定してください" >&2; exit 1; }

# iconset（16〜512 の @1x/@2x。512@2x が 1024）。各 PNG のメタデータを取り除く
SET="$WORK/AppIcon.iconset"
mkdir -p "$SET"
for size in 16 32 128 256 512; do
  sips -s format png -z "$size" "$size" "$SRC" --out "$SET/icon_${size}x${size}.png" >/dev/null
  d=$((size * 2))
  sips -s format png -z "$d" "$d" "$SRC" --out "$SET/icon_${size}x${size}@2x.png" >/dev/null
done
png_meta strip "$SET"/*.png
png_meta check "$SET"/*.png
iconutil -c icns "$SET" -o "$WORK/AppIcon.icns"
png_meta strip-icns "$WORK/AppIcon.icns"

# 作ったものを確かめる（icns を直接読んで 10 サイズ・メタデータなし。iconutil でも読めること）
png_meta check-icns "$WORK/AppIcon.icns"
iconutil -c iconset "$WORK/AppIcon.icns" -o "$WORK/check.iconset"
COUNT="$(find "$WORK/check.iconset" -name '*.png' | wc -l | tr -d ' ')"
[ "$COUNT" = 10 ] || { echo "icns の中身が足りません（${COUNT} 枚）" >&2; exit 1; }

# 確かめてから置き換える（同じフォルダの一時ファイル → mv で原子的に）
mkdir -p Resources
# 一時ファイルは実行ごとに個別の名前（同時に実行しても互いに上書きしない）。mv は同じフォルダの中なので原子的
NEW="$(mktemp "Resources/.AppIcon.icns.XXXXXX")"
cp "$WORK/AppIcon.icns" "$NEW"
mv -f "$NEW" "$OUT"
echo "icon: $(pwd)/${OUT}（10 サイズ・メタデータなし）"
