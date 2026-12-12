#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
source "$project_root/scripts/native-toolchain.sh"
source "$project_root/scripts/signing.sh"
identity="$(voice_draft_signing_identity)"
[[ "$identity" != '-' ]] || { echo 'This test requires a stable signing identity.' >&2; exit 1; }

qa="$(mktemp -d "$build_root/upgrade.XXXXXX")"
trap 'rm -rf "$qa"' EXIT
id="$(uuidgen)"
for target in WRITER READER; do
  output="$qa/$target"
  mkdir "$output"
  flags=("${swift_flags[@]}" -parse-as-library -enable-testing -I "$output")
  for module in DictationContracts LocalData; do
    sources=()
    while IFS= read -r -d '' file; do
      sources+=("$file")
    done < <(find "$project_root/Sources/$module" -name '*.swift' -type f -print0)
    "$swiftc" "${flags[@]}" -whole-module-optimization -emit-module -emit-object \
      -module-name "$module" -emit-module-path "$output/$module.swiftmodule" \
      -o "$output/$module.o" "${sources[@]}"
  done
  exe="$output/SigningProbe"
  "$swiftc" "${flags[@]}" -D "$target" "$project_root/scripts/SigningProbe.swift" \
    "$output/DictationContracts.o" "$output/LocalData.o" -o "$exe"
  /usr/bin/codesign -f -s "$identity" -i com.jerryxin.voicedraft.signing-probe \
    --options runtime --timestamp=none "$exe"
  /usr/bin/codesign --verify --strict "$exe"
  /usr/bin/codesign -d -r- "$exe" 2>&1 | sed -n 's/^designated => //p' > "$output/requirement"
  test -s "$output/requirement"
  /usr/bin/codesign -d --verbose=4 "$exe" 2>&1 | sed -n 's/^CDHash=//p' > "$output/hash"
  test -s "$output/hash"
done
cmp "$qa/WRITER/requirement" "$qa/READER/requirement"
if cmp -s "$qa/WRITER/hash" "$qa/READER/hash"; then
  echo 'FAIL expected two distinct binaries' >&2
  exit 1
fi
echo 'PASS different client builds with the same signing requirement'
for operation in write restart; do
  "$qa/WRITER/SigningProbe" "$operation" "$qa/credentials" "$id"
done
for operation in upgrade remove verify-deletion; do
  "$qa/READER/SigningProbe" "$operation" "$qa/credentials" "$id"
done
