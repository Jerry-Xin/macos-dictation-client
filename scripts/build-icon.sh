#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
destination="${1:?Expected a destination .icns path}"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
icons="$temp/HeyType.iconset"
mkdir "$icons"
for size in 16 32 128 256 512; do
  for scale in 1 2; do
    suffix=""
    if [[ "$scale" == 2 ]]; then suffix="@2x"; fi
    pixels=$((size * scale))
    /usr/bin/sips -z "$pixels" "$pixels" "$project_root/packaging/HeyType.png" \
      --out "$icons/icon_${size}x${size}${suffix}.png" >/dev/null
  done
done
/usr/bin/iconutil -c icns "$icons" -o "$destination"
