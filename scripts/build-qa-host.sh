#!/bin/bash
# Offline test host. Rebuild for an independent temporary data set. Reopening
# the same build retains changes in that build's QA directory only.
set -euo pipefail
project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$project_root/scripts/native-toolchain.sh"
stage="$(mktemp -d "$build_root/qa-host.XXXXXXXX")"
app="$stage/HeyType QA.app"
resources="$app/Contents/Resources"
mkdir -p "$resources" "$app/Contents/MacOS"

# The QA runner has no DictationApp entry point or Google/OpenAI adapters.
objects=()
for target in DictationContracts MacIntegration SessionCore LocalData AppUI; do
    sources=()
    while IFS= read -r -d '' file; do sources+=("$file"); done < <(
        /usr/bin/find "$project_root/Sources/$target" -type f -name '*.swift' -print0
    )
    "$swiftc" "${swift_flags[@]}" -enable-testing -parse-as-library -whole-module-optimization \
        -emit-module -emit-object -module-name "$target" -I "$stage" \
        -emit-module-path "$stage/$target.swiftmodule" -o "$stage/$target.o" "${sources[@]}"
    objects+=("$stage/$target.o")
done

binary="$app/Contents/MacOS/HeyTypeQA"
"$swiftc" "${swift_flags[@]}" -parse-as-library -I "$stage" "$project_root/scripts/QAHost.swift" \
    "${objects[@]}" -o "$binary"
plist="$app/Contents/Info.plist"
cp "$project_root/packaging/Info.plist" "$plist"
plutil -replace CFBundleDisplayName -string "HeyType QA" "$plist"
plutil -replace CFBundleName -string "HeyType QA" "$plist"
plutil -replace CFBundleExecutable -string HeyTypeQA "$plist"
plutil -replace CFBundleIdentifier -string com.jerryxin.heytype.qa "$plist"
plutil -insert FixtureID -string "$(/usr/bin/uuidgen)" "$plist"
plutil -remove NSMicrophoneUsageDescription "$plist"
plutil -remove LSUIElement "$plist"
icon="$project_root/.build/HeyType.app/Contents/Resources/HeyType.icns"
if [[ -f "$icon" && "$icon" -nt "$project_root/packaging/HeyType.png" ]]; then
    cp "$icon" "$resources/HeyType.icns"
else
    "$project_root/scripts/build-icon.sh" "$resources/HeyType.icns"
fi

# Render two short fictional phrases to files only, never through a speaker.
for id in A B; do
    phrase='请查一下 Cloud Code'
    [[ "$id" == A ]] || phrase='周五下午开会'
    if /usr/bin/say -v Tingting -o "$stage/$id.aiff" "$phrase" 2>/dev/null &&
        /usr/bin/afconvert -c 1 -f WAVE -d LEI16@16000 "$stage/$id.aiff" "$stage/$id.wav" 2>/dev/null; then
        /usr/bin/python3 - "$stage/$id.wav" "$resources/$id.pcm" <<'PY'
import pathlib, sys, wave
with wave.open(sys.argv[1], "rb") as wav:
    assert (wav.getnchannels(), wav.getframerate(), wav.getsampwidth()) == (1, 16000, 2)
    samples = wav.readframes(wav.getnframes())
    if any(samples):
        pathlib.Path(sys.argv[2]).write_bytes(samples)
PY
    fi
    if [[ ! -s "$resources/$id.pcm" ]]; then
        echo "Speech voice unavailable. Using non-speech pulse fixture $id." >&2
    fi
done

/usr/bin/codesign --force --sign - --timestamp=none "$app"
/usr/bin/codesign --verify --strict "$app"
"$binary" --verify-fixtures >&2
printf '%s\n' "$app"
