# Shared SDK and module setup for local builds and CLT tests.
swiftc="$(/usr/bin/xcrun --find swiftc)"
sdk="${VOICE_DRAFT_SDK:-$(/usr/bin/xcrun --sdk macosx --show-sdk-path)}"
if [[ -z "${VOICE_DRAFT_SDK:-}" ]] &&
   [[ "$(basename "$sdk")" == MacOSX15*.sdk ]] &&
   [[ "$("$swiftc" --version)" == *"Apple Swift version 5.10"* ]]; then
  sdk_directory="$(dirname "$sdk")"
  for candidate in "$sdk_directory/MacOSX14.5.sdk" "$sdk_directory/MacOSX14.4.sdk"; do
    if [[ -d "$candidate" ]]; then
      sdk="$candidate"
      break
    fi
  done
fi

build_root="$project_root/.build/native"
module_cache="$build_root/module-cache"
mkdir -p "$module_cache"

swift_flags=(-sdk "$sdk" -target arm64-apple-macosx14.0 -module-cache-path "$module_cache")

# Some CLT updates leave two identical SwiftBridging module declarations.
# Hide the stale map only inside this compiler invocation.
include_dir="$(dirname "$swiftc")/../include/swift"
legacy_map="$include_dir/module.modulemap"
current_map="$include_dir/bridging.modulemap"
if [[ -f "$legacy_map" && -f "$current_map" ]] &&
   [[ "$(grep -c '^module ' "$legacy_map")" == 1 ]] &&
   [[ "$(grep -c '^module ' "$current_map")" == 1 ]] &&
   grep -q '^module SwiftBridging {' "$legacy_map" &&
   cmp -s <(sed -n '/^module SwiftBridging {/, $p' "$legacy_map") \
          <(sed -n '/^module SwiftBridging {/, $p' "$current_map"); then
  legacy_map="$(cd "$include_dir" && pwd -P)/module.modulemap"
  toolchain_support="$build_root/toolchain-support"
  mkdir -p "$toolchain_support"
  /usr/bin/python3 - "$legacy_map" "$toolchain_support" <<'PYTHON'
import json
import sys
import tempfile
from pathlib import Path

legacy_map, directory = sys.argv[1:]
directory = Path(directory)
empty_map = directory / "empty.modulemap"
with empty_map.open("a"):
    pass
overlay = {
    "version": 0,
    "use-external-names": False,
    "roots": [{
        "type": "file",
        "name": legacy_map,
        "external-contents": str(empty_map),
    }],
}
overlay_path = directory / "sdk-overlay.json"
contents = json.dumps(overlay)
if not overlay_path.exists() or overlay_path.read_text(encoding="utf-8") != contents:
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=directory, delete=False) as handle:
        handle.write(contents)
    Path(handle.name).replace(overlay_path)
PYTHON
  swift_flags+=(-vfsoverlay "$toolchain_support/sdk-overlay.json"
                -Xcc -ivfsoverlay -Xcc "$toolchain_support/sdk-overlay.json")
fi

targets=(DictationContracts AudioCapture MacIntegration GoogleProvider OpenAIProvider QwenProvider AppleProvider
         ZipformerProvider SessionCore HeyTypeCloud LocalData AppUI DictationApp)
