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
for status in Invalid 'In Progress' Rejected; do
    printf '{"status":"%s"}' "$status" > "$testdir/status.json"
    if release_accepted "$testdir/status.json"; then exit 1; fi
done
echo '{"status":"Accepted"}' > "$testdir/status.json"
release_accepted "$testdir/status.json"
echo "PASS Developer ID selection, disk image payload and notarization status checks"
