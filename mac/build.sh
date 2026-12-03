#!/bin/bash
# wakepi.app をビルドする。hardened runtime 付きで署名する。
# 使い方: [WAKEPI_SIGN_IDENTITY="Developer ID Application: …"] ./build.sh [出力先ディレクトリ (既定: カレント)]
# 署名は既定で ad-hoc。ad-hoc だとキーチェーン項目の ACL が cdhash に結びつき、作り直すたびに許可を求められる。
# Developer ID で署名すると Team ID に結びつくので、版を上げても聞かれない。
# 置き場所は /Applications。ほかの場所だとメニューバーがアイコンの持ち主をパスで記録し、
# Dimble などが何かを隠している間 macOS がアイコンを外す。
set -euo pipefail
cd "$(dirname "$0")"
out=${1:-.}
identity=${WAKEPI_SIGN_IDENTITY:--}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
app="$tmp/wakepi.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$tmp/AppIcon.iconset"
cp Info.plist "$app/Contents/"
# アイコン: AppIcon.png を角丸に収めて .icns にする
/usr/bin/swift icon.swift AppIcon.png "$tmp/icon1024.png"
for s in 16 32 128 256 512; do
  sips -z $s $s "$tmp/icon1024.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$tmp/icon1024.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns -o "$app/Contents/Resources/AppIcon.icns" "$tmp/AppIcon.iconset"
/usr/bin/swiftc -O -o "$app/Contents/MacOS/wakepi" main.swift
timestamp=--timestamp; [ "$identity" = - ] && timestamp=--timestamp=none
codesign --force --sign "$identity" --options runtime "$timestamp" "$app"
mkdir -p "$out"
rm -rf "$out/wakepi.app"
mv "$app" "$out/"
echo "built $out/wakepi.app"
