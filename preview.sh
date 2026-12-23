#!/bin/bash
# 打一个本机试用的 modaClean.app：preview.sh <输出目录>。正式打包等接入发版流程时再换成共享脚本。
set -euo pipefail
cd "$(dirname "$0")"
app="${1:?用法：preview.sh <输出目录>}/modaClean.app"
if [[ -e "$app" && "$(defaults read "$app/Contents/Info" CFBundleIdentifier 2>/dev/null)" != com.modainnovation.modaclean ]]; then
    echo "$app 不是 modaClean，不覆盖" >&2
    exit 1
fi
swift build -c release
products=$(swift build -c release --show-bin-path)
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/Info.plist "$app/Contents/"
cp "$products/modaClean" "$app/Contents/MacOS/"
icons=$(mktemp -d)/modaClean.iconset
mkdir "$icons"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" Resources/modaClean.png --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -z "$((size * 2))" "$((size * 2))" Resources/modaClean.png --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/modaClean.icns"
for bundle in "$products"/ModaKit_*.bundle; do ditto "$bundle" "$app/Contents/Resources/$(basename "$bundle")"; done
codesign --force --sign - "$app"
echo "$app"
