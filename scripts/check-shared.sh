#!/usr/bin/env bash
# Verifies that the code shared by the Mac and iOS clients is identical (iOS design 3; run before a release).
# Usage: scripts/check-shared.sh <path-to-the-other-repository>
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
other=$(cd "${1:?usage: $0 <other-repo>}" && pwd)
status=0
digest() { (cd "$1" && find "$2" -type f ! -name Platform.swift 2>/dev/null | LC_ALL=C sort | xargs shasum -a 256 2>/dev/null || true); }
for path in Sources/HeyTypeCloud Tests/HeyTypeCloudTests Tests/HeyTypeCloudIntegrationTests \
            Sources/AppleProvider Sources/ZipformerProvider \
            Sources/DictationContracts/History.swift \
            Sources/DictationContracts/CloudContracts.swift \
            Sources/DictationContracts/Settings.swift \
            Sources/DictationContracts/SpeechRoute.swift \
            Sources/DictationContracts/DictationPrompt.swift \
            Sources/DictationContracts/DictionaryVocabulary.swift \
            Sources/DictationContracts/ContextSanitizer.swift \
            Sources/DictationContracts/WhisperGainNormalizer.swift \
            Sources/DictationContracts/StreamingContracts.swift \
            Sources/DictationContracts/VoiceInstruction.swift \
            Sources/DictationContracts/HTTPTransport.swift \
            Sources/DictationContracts/ModelCatalog.swift \
            Sources/DictationContracts/NetworkGate.swift \
            Sources/DictationContracts/RealtimeConnection.swift \
            Sources/DictationContracts/RealtimeSegments.swift \
            Sources/DictationContracts/TextTask.swift; do
  if [ "$(digest "$here" "$path")" != "$(digest "$other" "$path")" ]; then
    echo "DIFFERS: $path"; status=1
  else
    echo "same:    $path"
  fi
done
exit $status
