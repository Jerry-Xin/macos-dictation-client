#!/bin/bash
set -euo pipefail

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build_root="$project_root/.build"
app="$build_root/Voice Draft.app"
configuration="${CONFIGURATION:-debug}"
signing_identity="${VOICE_DRAFT_SIGNING_IDENTITY:--}"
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

stage="$(mktemp -d "$build_root/voice-draft-package.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
staged_app="$stage/Voice Draft.app"

mkdir -p "$staged_app/Contents/MacOS"
install -m 644 "$project_root/packaging/Info.plist" "$staged_app/Contents/Info.plist"
install -m 755 "$executable" "$staged_app/Contents/MacOS/DictationApp"
/usr/bin/codesign --force --sign "$signing_identity" --timestamp=none "$staged_app"
/usr/bin/codesign --verify --strict "$staged_app"

rm -rf "$app"
mv "$staged_app" "$app"
printf '%s\n' "$app"
