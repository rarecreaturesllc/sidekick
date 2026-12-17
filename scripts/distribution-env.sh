if [[ -z "${SIDEKICK_SIGN_ID:-}" ]]; then
  SIDEKICK_SIGN_ID=$(security find-identity -v -p codesigning | awk '/"Developer ID Application:/ {print $2}')
fi
[[ "$SIDEKICK_SIGN_ID" =~ ^[0-9a-fA-F]{40}$ ]] &&
  security find-identity -v -p codesigning | grep '"Developer ID Application:' | grep -iF "$SIDEKICK_SIGN_ID" >/dev/null ||
  { echo "Select one Developer ID Application fingerprint in SIDEKICK_SIGN_ID." >&2; exit 1; }
export SIDEKICK_SIGN_ID
export CONFIGURATION=release
if [[ -n "${SIDEKICK_NOTARY_PROFILE:-}" ]]; then
  auth=(--keychain-profile "$SIDEKICK_NOTARY_PROFILE")
else
  auth=(--key "${ASC_KEY_PATH:?}" --key-id "${ASC_KEY_ID:?}" --issuer "${ASC_ISSUER_ID:?}")
fi
