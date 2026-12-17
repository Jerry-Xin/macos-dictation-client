#!/bin/bash
set -euo pipefail

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
configuration="${1:-debug}"
case "$configuration" in
  debug) optimization=(-Onone -g -D DEBUG) ;;
  release) optimization=(-O) ;;
  *) printf 'Unknown build configuration: %s\n' "$configuration" >&2; exit 2 ;;
esac

source "$project_root/scripts/native-toolchain.sh"
output="$build_root/$configuration"
mkdir -p "$output"
compile_dir="$(mktemp -d "$build_root/build.XXXXXX")"
trap 'rm -rf "$compile_dir"' EXIT

# Compile the SwiftPM targets in dependency order, then link one executable.
objects=()
for target in "${targets[@]}"; do
  sources=()
  while IFS= read -r -d '' source; do
    sources+=("$source")
  done < <(/usr/bin/find "$project_root/Sources/$target" -type f -name '*.swift' -print0)
  if (( ! ${#sources[@]} )); then
    printf 'No Swift sources in %s\n' "$target" >&2
    exit 1
  fi
  printf 'Compiling %s\n' "$target" >&2
  object="$compile_dir/$target.o"
  "$swiftc" "${swift_flags[@]}" "${optimization[@]}" -whole-module-optimization \
    -parse-as-library -emit-module -emit-object -module-name "$target" \
    -I "$compile_dir" -emit-module-path "$compile_dir/$target.swiftmodule" \
    -o "$object" "${sources[@]}"
  objects+=("$object")
done

"$swiftc" "${swift_flags[@]}" "${objects[@]}" -o "$compile_dir/DictationApp"
mv "$compile_dir/DictationApp" "$output/DictationApp"
printf '%s\n' "$output/DictationApp"
