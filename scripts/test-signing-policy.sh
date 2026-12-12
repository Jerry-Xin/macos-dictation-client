#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/signing.sh"
project_root="$(mktemp -d)"
trap 'rm -rf "$project_root"' EXIT
git -C "$project_root" init -q
unset VOICE_DRAFT_SIGNING_IDENTITY
if voice_draft_signing_identity >/dev/null 2>&1; then
    echo 'Missing signing configuration should fail closed.' >&2
    exit 1
fi
git -C "$project_root" config --local voicedraft.signingIdentity 'Local identity'
[[ "$(voice_draft_signing_identity)" == 'Local identity' ]]
[[ "$(VOICE_DRAFT_SIGNING_IDENTITY='Apple Development: Example' voice_draft_signing_identity)" == 'Apple Development: Example' ]]
[[ "$(VOICE_DRAFT_SIGNING_IDENTITY=- voice_draft_signing_identity)" == '-' ]]
[[ "$(voice_draft_signing_identity)" == 'Local identity' ]]
echo 'PASS signing configuration, Apple override and explicit ad hoc opt-in'
