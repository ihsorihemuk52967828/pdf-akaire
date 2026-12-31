#!/bin/sh
# PDF赤入れ.app を組み立てる。katabami（macOS）で実行する。
# 使い方: sh build.sh [出力先フォルダ]   既定は ~/Applications
set -eu
cd "$(dirname "$0")"
OUT_DIR="${1:-$HOME/Applications}"
APP="$OUT_DIR/PDF赤入れ.app"
PKG="$(cd .. && pwd)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/lib" "$APP/Contents/Resources/ja.lproj"

cp Info.plist "$APP/Contents/Info.plist"
cp ja.lproj/InfoPlist.strings ja.lproj/Localizable.strings "$APP/Contents/Resources/ja.lproj/"
cp "$PKG/index.html" "$APP/Contents/Resources/index.html"
cp "$PKG/sample.pdf" "$APP/Contents/Resources/sample.pdf"
cp "$PKG/lib/pdf.min.js" "$PKG/lib/pdf.worker.min.js" "$PKG/lib/pdf-lib.min.js" \
   "$APP/Contents/Resources/lib/"

# アイコン
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z $size $size AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z $double $double AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

swiftc -O -target arm64-apple-macosx12.0 -o /tmp/PDFProof-arm64 main.swift \
  -framework Cocoa -framework WebKit
swiftc -O -target x86_64-apple-macosx12.0 -o /tmp/PDFProof-x86_64 main.swift \
  -framework Cocoa -framework WebKit
lipo -create /tmp/PDFProof-arm64 /tmp/PDFProof-x86_64 \
  -output "$APP/Contents/MacOS/PDFProof"

codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "built: $APP"
