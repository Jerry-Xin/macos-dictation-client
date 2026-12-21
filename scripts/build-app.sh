#!/bin/bash
set -euo pipefail

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build_root="$project_root/.build"
app="$build_root/HeyType.app"
configuration="${CONFIGURATION:-debug}"
source "$project_root/scripts/signing.sh"
signing_identity="$(voice_draft_signing_identity)"
build_system="${VOICE_DRAFT_BUILD_SYSTEM:-auto}"

# Do not replace the current app if any regression test fails.
"$project_root/scripts/test.sh" >&2

build_options=(--package-path "$project_root" --arch arm64 --configuration "$configuration" "$@")
case "$build_system" in
  native) executable="$("$project_root/scripts/build-native.sh" "$configuration")" ;;
  swiftpm|auto)
    if swift build "${build_options[@]}" --product DictationApp; then
      bin_path="$(swift build "${build_options[@]}" --show-bin-path)"
      executable="$bin_path/DictationApp"
    elif [[ "$build_system" == auto ]]; then
      printf 'SwiftPM failed. Trying the direct compiler build.\n' >&2
      executable="$("$project_root/scripts/build-native.sh" "$configuration")"
    else
      exit 1
    fi
    ;;
  *) printf 'Unknown build system: %s\n' "$build_system" >&2; exit 2 ;;
esac
/usr/bin/plutil -lint "$project_root/packaging/Info.plist"

stage="$(mktemp -d "$build_root/heytype-package.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
staged_app="$stage/HeyType.app"

mkdir -p "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources"
"$project_root/scripts/build-icon.sh" "$staged_app/Contents/Resources/HeyType.icns"
install -m 644 "$project_root/packaging/Info.plist" "$staged_app/Contents/Info.plist"
# Default API address, injected only at packaging time so real addresses never enter git.
# Set HEYTYPE_SERVER_URL in the environment or in the untracked .env.local (see README).
server_url="${HEYTYPE_SERVER_URL:-}"
if [[ -z "$server_url" && -f "$project_root/.env.local" ]]; then
  server_url="$(sed -n 's/^[[:space:]]*HEYTYPE_SERVER_URL[[:space:]]*=[[:space:]]*//p' "$project_root/.env.local" | tail -n 1 | tr -d "\"'\r")"
fi
if [[ -n "$server_url" ]]; then
  /usr/libexec/PlistBuddy -c "Add :HeyTypeServerURL string $server_url" "$staged_app/Contents/Info.plist"
  printf 'Injected default API address from local config.\n' >&2
fi
if [[ "$configuration" == debug ]]; then
  # Debug builds may talk to a local heytype-api over http:// (Mac design 9.1). Never in release builds.
  /usr/libexec/PlistBuddy -c 'Add :NSAppTransportSecurity dict' \
    -c 'Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true' "$staged_app/Contents/Info.plist"
fi
install -m 755 "$executable" "$staged_app/Contents/MacOS/DictationApp"
if [[ "$signing_identity" == "-" ]]; then
  /usr/bin/codesign --force --sign - --timestamp=none "$staged_app"
else
  timestamp=--timestamp=none
  if [[ "${HEYTYPE_DISTRIBUTION:-0}" == 1 ]]; then timestamp=--timestamp; fi
  /usr/bin/codesign --force --options runtime --entitlements "$project_root/packaging/Audio.entitlements" \
    --sign "$signing_identity" "$timestamp" "$staged_app"
fi
/usr/bin/codesign --verify --strict --deep "$staged_app"
"$project_root/scripts/test-branding.sh" "$staged_app" >&2

rm -rf "$app"
mv "$staged_app" "$app"
printf '%s\n' "$app"
