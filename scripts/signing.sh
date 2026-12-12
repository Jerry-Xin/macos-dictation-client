# Sourced by the packager and the upgrade test. The fingerprint is local to
# the checkout. Never guess among a user's certificates or silently fall back.
voice_draft_signing_identity() {
  local identity
  identity="${VOICE_DRAFT_SIGNING_IDENTITY:-}"
  if [[ -z "$identity" ]]; then
    identity="$(git -C "$project_root" config --local --get voicedraft.signingIdentity || true)"
  fi
  if [[ -z "$identity" ]]; then
    printf '%s\n' 'Set voicedraft.signingIdentity in local git config or set VOICE_DRAFT_SIGNING_IDENTITY. Use - only for an explicit ad hoc build.' >&2
    return 1
  fi
  printf '%s\n' "$identity"
}
