#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
source "$project_root/scripts/native-toolchain.sh"
source "$project_root/scripts/signing.sh"
identity="$(voice_draft_signing_identity)"
[[ "$identity" != '-' ]] || exit 1
name=com.jerryxin.voicedraft.keychain
flags=(-O)
if [[ "${2:-}" == probe ]]; then
  name=com.jerryxin.voicedraft.signing-probe.keychain
  flags+=(-D SIGNING_PROBE)
fi
service="$1/Contents/XPCServices/$name.xpc"
mkdir -p "$service/Contents/MacOS"
sed "s/com.jerryxin.voicedraft.keychain/$name/g" "$project_root/packaging/KeychainInfo.plist" > "$service/Contents/Info.plist"
"$swiftc" "${swift_flags[@]}" "${flags[@]}" -whole-module-optimization -module-name VoiceDraftKeychain \
  -D KEYCHAIN_SERVICE "$project_root/Sources/LocalData/KeychainBridge.swift" \
  "$project_root/packaging/KeychainService.swift" -o "$service/Contents/MacOS/VoiceDraftKeychain"
/usr/bin/codesign --force --options runtime --sign "$identity" --timestamp=none "$service"
/usr/bin/codesign --verify --strict "$service"
/usr/bin/plutil -insert VoiceDraftKeychainService -bool true "$1/Contents/Info.plist"
