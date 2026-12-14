#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/release.sh"
testdir="$(mktemp -d)"
trap 'rm -rf "$testdir"' EXIT
fp=ABCDEF0123456789ABCDEF0123456789ABCDEF01
fixture="  1) $fp \"Developer ID Application: Example (TEST000001)\""
release_identity_valid "$fp" <<<"$fixture"
for other in '-' '' ABCDEF FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF; do
    if release_identity_valid "$other" <<<"$fixture"; then exit 1; fi
done
if release_identity_valid "$fp" <<<"1) $fp \"Apple Development: Example\""; then exit 1; fi
mkdir -p "$testdir/HeyType.app/Contents"
touch "$testdir/HeyType.app/Contents/test" "$testdir/secret.p8"
release_payload "$testdir/HeyType.app" "$testdir/payload"
[[ -f "$testdir/payload/HeyType.app/Contents/test" && ! -f "$testdir/payload/secret.p8" ]]
[[ "$(readlink "$testdir/payload/Applications")" == /Applications ]]
root="$(cd "$(dirname "$0")/.." && pwd)"
/usr/bin/python3 - "$root/packaging/dmg-layout.py" <<'PYTEST'
import runpy, sys
layout = runpy.run_path(sys.argv[1])
width, height = layout["SIZE"]
left, right = (layout["ITEMS"][name] for name in ("HeyType.app", "Applications"))
assert 480 <= width <= 640 and 300 <= height <= 400
assert 85 < left[0] < width / 2 - 110 and left[0] + right[0] == width
assert 155 <= left[1] == right[1] <= height - 130
assert height + layout["TITLE_BAR"] == 360
prefs = layout["icon_preferences"](b"fixture")
assert prefs["backgroundImageAlias"] == b"fixture" and prefs["backgroundType"] == 2
assert prefs["arrangeBy"] == "none" and prefs["iconSize"] == 112
assert all(prefs["backgroundColor" + c] == 1.0 for c in ("Red", "Green", "Blue"))
PYTEST
mv "$testdir/payload" "$testdir/image"
release_background "$testdir"
[[ -s "$testdir/image/.background.tiff" ]]
for spec in "guide.png 560 332" "guide@2x.png 1120 664"; do
    read -r file w h <<<"$spec"
    size="$(/usr/bin/sips -g pixelWidth -g pixelHeight "$testdir/$file")"
    grep -q "pixelWidth: $w$" <<<"$size"
    grep -q "pixelHeight: $h$" <<<"$size"
done
echo "PASS drag-to-install layout and Retina background"
for status in Invalid 'In Progress' Rejected; do
    printf '{"status":"%s"}' "$status" > "$testdir/status.json"
    if release_accepted "$testdir/status.json"; then exit 1; fi
done
echo '{"status":"Accepted"}' > "$testdir/status.json"
release_accepted "$testdir/status.json"
echo "PASS Developer ID selection, disk image payload and notarization status checks"
