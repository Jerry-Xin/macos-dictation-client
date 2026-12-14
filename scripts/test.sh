#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$project_root"
"$project_root/scripts/test-signing-policy.sh"
"$project_root/scripts/test-release.sh"
"$project_root/scripts/test-branding.sh"

# Never retry a failed XCTest run under a different runner.
if /usr/bin/xcrun --find xctest >/dev/null 2>&1; then
  exec swift test --arch arm64
fi

printf 'XCTest unavailable. Running Swift test sources with the CLT assertion subset.\n'
source "$project_root/scripts/native-toolchain.sh"
tmp="$(mktemp -d "$build_root/test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
flags=("${swift_flags[@]}" -parse-as-library -enable-testing -I "$tmp")
objects=()
compile_module() {
  local name="$1" dir="$2" source
  shift 2
  local sources=()
  while IFS= read -r -d '' source; do
    sources+=("$source")
  done < <(find "$dir" -type f -name '*.swift' -print0)
  "$swiftc" "${flags[@]}" -whole-module-optimization -emit-module -emit-object \
    -module-name "$name" -emit-module-path "$tmp/$name.swiftmodule" \
    -o "$tmp/$name.o" "$@" "${sources[@]}"
  objects+=("$tmp/$name.o")
}

compile_module XCTest scripts/clt
for target in "${targets[@]}"; do
  [[ "$target" == DictationApp ]] || compile_module "$target" "Sources/$target"
done
for dir in Tests/*Tests; do
  compile_module "${dir##*/}" "$dir" -Xfrontend -emit-symbol-graph \
    -Xfrontend -emit-symbol-graph-dir -Xfrontend "$tmp" \
    -Xfrontend -symbol-graph-minimum-access-level -Xfrontend internal
done
/usr/bin/python3 scripts/clt/discover.py "$tmp" > "$tmp/Run.swift"
"$swiftc" "${flags[@]}" "$tmp/Run.swift" "${objects[@]}" -o "$tmp/run-tests"
"$tmp/run-tests"
