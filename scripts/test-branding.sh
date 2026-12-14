#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
if [[ $# -eq 1 ]]; then
  bundle="$1"
  [[ "$(basename "$bundle")" == HeyType.app ]]
  plist="$bundle/Contents/Info.plist"
  icon="$bundle/Contents/Resources/HeyType.icns"
else
  plist=packaging/Info.plist
fi
for name in CFBundleName CFBundleDisplayName; do
  [[ "$(/usr/libexec/PlistBuddy -c "Print :$name" "$plist")" == HeyType ]]
done
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$plist")" == HeyType.icns ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" == com.jerryxin.voicedraft ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :NSMicrophoneUsageDescription' "$plist")" == *HeyType* ]]
# The offline suite checks the artwork without relying on macOS icon services.
# Packaging also verifies the actual signed bundle and all its icon renditions.
if [[ $# -eq 0 ]]; then
  info="$(/usr/bin/sips -g pixelWidth -g pixelHeight -g hasAlpha packaging/HeyType.png)"
  width="$(awk '/pixelWidth:/ {print $2}' <<< "$info")"
  height="$(awk '/pixelHeight:/ {print $2}' <<< "$info")"
  [[ "$width" == "$height" && "$width" -ge 1024 ]]
  grep -q 'hasAlpha: yes' <<< "$info"
  echo "PASS HeyType identity, retained bundle ID and transparent square master icon"
  exit 0
fi
/usr/bin/iconutil -c iconset "$icon" -o "$temp/check.iconset"
for size in 16 32 128 256 512; do
  for scale in 1 2; do
    suffix=""
    if [[ "$scale" == 2 ]]; then suffix="@2x"; fi
    pixels=$((size * scale))
    file="$temp/check.iconset/icon_${size}x${size}${suffix}.png"
    info="$(/usr/bin/sips -g pixelWidth -g pixelHeight -g hasAlpha "$file")"
    grep -Eq "pixelWidth: $pixels$" <<< "$info"
    grep -Eq "pixelHeight: $pixels$" <<< "$info"
    grep -q 'hasAlpha: yes' <<< "$info"
  done
done
echo "PASS HeyType name, retained bundle ID and ten transparent icon sizes"
