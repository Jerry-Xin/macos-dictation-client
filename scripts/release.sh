#!/bin/bash
# Local Developer ID distribution. No publishing or credential provisioning.
set -euo pipefail
export LC_ALL=C

release_identity_valid() {
    local fingerprint="$1"
    [[ "$fingerprint" =~ ^[A-F0-9]{40}$ ]] || return 1
    awk -v wanted="$fingerprint" '$2 == wanted && /"Developer ID Application: / { found=1 } END { exit !found }'
}

release_verify_signature() {
    local item="$1" fingerprint="$2" prefix details actual
    /usr/bin/codesign --verify --strict --deep "$item"
    details="$(/usr/bin/codesign -dvvv "$item" 2>&1)"
    grep -q '^Authority=Developer ID Application: ' <<<"$details"
    grep -q '^Timestamp=' <<<"$details"
    if [[ "$item" == *.app ]]; then
        grep -q 'flags=.*(runtime)' <<<"$details"
        grep -qx 'Identifier=com.jerryxin.voicedraft' <<<"$details"
    fi
    prefix="$(mktemp -d "$root/.build/verify.XXXXXXXX")"
    /usr/bin/codesign -d --extract-certificates="$prefix/cert" "$item" 2>/dev/null
    actual="$(/usr/bin/openssl x509 -inform DER -in "$prefix/cert0" -sha1 -fingerprint -noout | cut -d= -f2 | tr -d :)"
    rm -rf "$prefix"
    [[ "$actual" == "$fingerprint" ]]
}

release_payload() {
    local app="$1" folder="$2"
    mkdir "$folder"
    /usr/bin/ditto "$app" "$folder/HeyType.app"
    ln -s /Applications "$folder/Applications"
}

release_background() (
    local stage="$1" project_root="$root" dimensions
    source "$root/scripts/native-toolchain.sh"
    dimensions="$(/usr/bin/python3 "$root/packaging/dmg-layout.py" dimensions)"
    "$swiftc" "${swift_flags[@]}" "$root/packaging/InstallerBackground.swift" -o "$stage/render"
    "$stage/render" "$stage" $dimensions
    /usr/bin/tiffutil -cathidpicheck "$stage/guide.png" "$stage/guide@2x.png" -out "$stage/image/.background.tiff"
)

release_image() (
    local stage="$1" image="$2" mnt
    release_background "$stage"
    /usr/bin/hdiutil create -fs HFS+ -volname HeyType -size 160m "$stage/working.dmg"
    # Keep the mount outside the staging directory, even if detach fails.
    mnt="$(mktemp -d /private/tmp/heytype-layout.XXXXXXXX)"
    trap 'if [[ -d "$mnt" ]]; then /usr/bin/hdiutil detach "$mnt" >/dev/null 2>&1 || true; rmdir "$mnt" 2>/dev/null || true; fi' EXIT
    /usr/bin/hdiutil attach -nobrowse -mountpoint "$mnt" "$stage/working.dmg"
    /usr/bin/ditto "$stage/image/HeyType.app" "$mnt/HeyType.app"
    /bin/cp -P "$stage/image/Applications" "$stage/image/.background.tiff" "$mnt/"
    "$root/.build/dmg-tools/bin/python" "$root/packaging/dmg-layout.py" write "$mnt"
    /usr/bin/hdiutil detach "$mnt"
    /usr/bin/hdiutil convert "$stage/working.dmg" -format UDZO -o "$image"
)

release_package() (
    local stage
    stage="$(mktemp -d "$root/.build/disk.XXXXXXXX")"
    trap 'rm -rf "$stage"' EXIT
    release_verify_signature "$root/.build/HeyType.app" "$identity"
    release_payload "$root/.build/HeyType.app" "$stage/image"
    release_image "$stage" "$stage/$name"
    /usr/bin/codesign --sign "$identity" --timestamp --identifier com.jerryxin.voicedraft.dmg "$stage/$name"
    release_verify_signature "$stage/$name" "$identity"
    /usr/bin/hdiutil verify "$stage/$name"
    mv "$stage/$name" "$pending"
    printf 'Signed DMG awaiting notarization at %s\n' "$pending"
)

release_prepare() (
    if ! "$root/.build/dmg-tools/bin/python" -c 'import ds_store, mac_alias'; then
        echo "Install the DMG packaging dependencies as described in README.md." >&2
        return 1
    fi
    HEYTYPE_DISTRIBUTION=1 CONFIGURATION=release VOICE_DRAFT_SIGNING_IDENTITY="$identity" \
        "$root/scripts/build-app.sh"
    release_package
)

release_accepted() {
    [[ "$(/usr/bin/plutil -extract status raw -o - "$1")" == Accepted ]]
}

release_notarize() {
    local profile="${HEYTYPE_NOTARY_PROFILE:-HeyType-Notary}" receipt id
    release_verify_signature "$pending" "$identity"
    receipt="$(mktemp "$dist/notary.XXXXXXXX")"
    echo "Saving Apple submission status to $receipt"
    /usr/bin/xcrun notarytool submit "$pending" --keychain-profile "$profile" --wait --output-format json >"$receipt"
    id="$(/usr/bin/plutil -extract id raw -o - "$receipt")"
    echo "Apple submission $id"
    /usr/bin/xcrun notarytool log "$id" --keychain-profile "$profile" "$receipt.log"
    if ! release_accepted "$receipt"; then
        echo "Notarization was not accepted. See $receipt.log" >&2
        return 1
    fi
    /usr/bin/xcrun stapler staple "$pending"
    /usr/bin/xcrun stapler validate "$pending"
    release_verify_signature "$pending" "$identity"
    /usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$pending"
    mv "$pending" "$dist/$name"
    (cd "$dist" && /usr/bin/shasum -a 256 "$name" >"$name.sha256" && /usr/bin/shasum -c "$name.sha256")
    printf 'Notarized DMG at %s\n' "$dist/$name"
}

release_main() {
    local action="${1:---release}" version build
    case "$action" in
        --prepare-only|--notarize|--release) ;;
        *) echo "Usage: scripts/release.sh [--prepare-only|--notarize]" >&2; return 2 ;;
    esac
    root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    identity="${HEYTYPE_DEVELOPER_ID:-$(git -C "$root" config --local --get heytype.developerID || true)}"
    if ! /usr/bin/security find-identity -v -p codesigning | release_identity_valid "$identity"; then
        echo "Set heytype.developerID to the full SHA-1 fingerprint of a valid Developer ID Application identity." >&2
        return 1
    fi
    version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$root/packaging/Info.plist")"
    build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$root/packaging/Info.plist")"
    [[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ && "$build" =~ ^[0-9]+$ ]]
    dist="$root/.build/distribution/$version-$build"
    name="HeyType-$version-arm64.dmg"
    mkdir -p "$dist/pending"
    pending="$dist/pending/$name"
    if [[ "$action" != --notarize ]]; then release_prepare; fi
    if [[ "$action" != --prepare-only ]]; then release_notarize; fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then release_main "$@"; fi
