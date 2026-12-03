#!/bin/bash
# WakepiScreenlock.app をビルドする。hardened runtime 付きの ad-hoc 署名。
# 使い方: ./build.sh [出力先ディレクトリ (既定: /Applications)]
# 置き場所は /Applications にする。ほかの場所 (~/Applications も) だとメニューバーがアイコンの持ち主を
# パスで記録し、Dimble などが何かを隠している間 macOS がアイコンを外す。
# キーチェーン項目の ACL は署名 (cdhash) に結びつくので、作り直すと初回だけキーチェーンが許可を求める。
set -euo pipefail
cd "$(dirname "$0")"
out=${1:-/Applications}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
app="$tmp/WakepiScreenlock.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$tmp/AppIcon.iconset"
cp Info.plist "$app/Contents/"
# アイコン: AppIcon.png を角丸に収めて .icns にする
/usr/bin/swift icon.swift AppIcon.png "$tmp/icon1024.png"
for s in 16 32 128 256 512; do
  sips -z $s $s "$tmp/icon1024.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$tmp/icon1024.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns -o "$app/Contents/Resources/AppIcon.icns" "$tmp/AppIcon.iconset"
/usr/bin/swiftc -O -o "$app/Contents/MacOS/wakepi-screenlock" main.swift
codesign --force --sign - --options runtime "$app"
mkdir -p "$out"
rm -rf "$out/WakepiScreenlock.app"
mv "$app" "$out/"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$out/WakepiScreenlock.app"
echo "built $out/WakepiScreenlock.app"
