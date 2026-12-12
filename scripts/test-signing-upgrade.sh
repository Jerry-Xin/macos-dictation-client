#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
source "$project_root/scripts/native-toolchain.sh"
source "$project_root/scripts/signing.sh"
identity="$(voice_draft_signing_identity)"
[[ "$identity" != '-' ]] || { echo 'This test requires a stable signing identity.' >&2; exit 1; }
qa="$(mktemp -d "$build_root/upgrade.XXXXXX")"
id="$(uuidgen)"
bundle=com.jerryxin.voicedraft.signing-probe
exe=Contents/MacOS/DictationApp
cleanup() {
  if [[ "${created:-}" == yes ]]; then
    "$qa/WRITER.app/$exe" remove "$id" || { echo "Cleanup failed for synthetic probe $id in $qa" >&2; exit 1; }
  fi
  rm -rf "$qa"
}
trap cleanup EXIT
for target in WRITER READER; do
  app="$qa/$target.app"
  mkdir -p "$app/Contents/MacOS"
  sed "s/com.jerryxin.voicedraft/$bundle/g" "$project_root/packaging/Info.plist" > "$app/Contents/Info.plist"
  "$swiftc" "${swift_flags[@]}" -D SIGNING_PROBE -D "$target" \
    "$project_root/Sources/LocalData/KeychainBridge.swift" "$project_root/scripts/SigningProbe.swift" -o "$app/$exe"
  "$project_root/scripts/build-keychain.sh" "$app" probe
  /usr/bin/codesign -f -s "$identity" --options runtime --timestamp=none "$app"
  /usr/bin/codesign --verify --strict --deep "$app"
  /usr/bin/codesign -d -r- "$app" 2>&1 | sed -n 's/^designated => //p' > "$qa/$target.req"
  test -s "$qa/$target.req"
  /usr/bin/codesign -d --verbose=4 "$app/Contents/XPCServices/$bundle.keychain.xpc" 2>&1 | sed -n 's/^CDHash=//p' > "$qa/$target.hash"
  test -s "$qa/$target.hash"
done
! cmp -s "$qa/WRITER.app/$exe" "$qa/READER.app/$exe" || exit 1
cmp "$qa/WRITER.req" "$qa/READER.req"
cmp "$qa/WRITER.hash" "$qa/READER.hash"
echo 'PASS different client binaries, same signing requirement and stable service hash'
ditto "$qa/READER.app" "$qa/OTHER.app"
/usr/bin/plutil -replace CFBundleIdentifier -string "$bundle.other" "$qa/OTHER.app/Contents/Info.plist"
/usr/bin/codesign -f -s "$identity" --options runtime --timestamp=none "$qa/OTHER.app"
"$qa/WRITER.app/$exe" write "$id"
created=yes
"$qa/OTHER.app/$exe" reject "$id"
"$qa/READER.app/$exe" read "$id"
"$qa/READER.app/$exe" remove "$id"
created=no
echo 'PASS synthetic credential survived upgrade with Keychain UI disabled and was removed'
