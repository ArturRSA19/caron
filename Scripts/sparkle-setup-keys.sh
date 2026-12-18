#!/usr/bin/env bash
set -euo pipefail

# One-time Sparkle EdDSA (Ed25519) key setup for Caron maintainers.
#
# - Uses Sparkle's official `generate_keys` tool, which stores the PRIVATE key
#   exclusively in your macOS Login Keychain (never in this repository).
# - Writes ONLY the PUBLIC key to `packaging/sparkle/public-ed-key.txt`, which
#   is safe to commit and automatically read by `Scripts/bundle-app.sh` and `Scripts/release.sh`.
# - Refuses to overwrite an existing key without explicit confirmation.
#
# Usage:
#   Scripts/sparkle-setup-keys.sh [--account <keychain-account>]

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ACCOUNT="${CARON_SPARKLE_ACCOUNT:-ed25519}"
PUBKEY_FILE="$ROOT_DIR/packaging/sparkle/public-ed-key.txt"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --account) ACCOUNT="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

GENERATE_KEYS_BIN="$ROOT_DIR/.build/artifacts/sparkle/Sparkle/bin/generate_keys"
if [[ ! -x "$GENERATE_KEYS_BIN" ]]; then
  echo "==> Sparkle CLI tools not found yet; running 'swift package resolve'..."
  (cd "$ROOT_DIR" && swift package resolve)
fi
if [[ ! -x "$GENERATE_KEYS_BIN" ]]; then
  echo "ERROR: Sparkle generate_keys binary not found at $GENERATE_KEYS_BIN" >&2
  exit 1
fi

read_trimmed_key() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  grep -vE '^[[:space:]]*(#|$)' "$file" | head -n 1 | tr -d '[:space:]' || true
}

validate_ed25519_pubkey() {
  local key="$1"
  [[ -n "$key" ]] || return 1
  local byte_len
  byte_len="$(printf '%s' "$key" | base64 -d 2>/dev/null | wc -c | tr -d ' ')" || return 1
  [[ "$byte_len" == "32" ]]
}

EXISTING_REPO_KEY="$(read_trimmed_key "$PUBKEY_FILE")"
EXISTING_KEYCHAIN_KEY="$("$GENERATE_KEYS_BIN" --account "$ACCOUNT" -p 2>/dev/null | tr -d '[:space:]' || true)"
# `generate_keys -p` prints an error message on stdout when no key exists yet; keep only a real key.
if ! validate_ed25519_pubkey "$EXISTING_KEYCHAIN_KEY"; then
  EXISTING_KEYCHAIN_KEY=""
fi

if [[ -n "$EXISTING_REPO_KEY" ]]; then
  echo "WARNING: A Sparkle public key already exists in $PUBKEY_FILE:"
  echo "  $EXISTING_REPO_KEY"
  echo ""
  echo "Replacing a published public key breaks automatic updates for every user on existing releases!"
  if [[ -n "$EXISTING_KEYCHAIN_KEY" && "$EXISTING_KEYCHAIN_KEY" == "$EXISTING_REPO_KEY" ]]; then
    echo "Your macOS Keychain (account '$ACCOUNT') already holds the matching private key."
  fi
  printf "Overwrite %s? [y/N]: " "$PUBKEY_FILE"
  read -r answer || answer=""
  case "$answer" in
    y|Y|yes|YES) ;;
    *)
      echo "Aborted. Existing key was NOT modified."
      exit 0
      ;;
  esac
fi

if [[ -n "$EXISTING_KEYCHAIN_KEY" ]]; then
  echo "==> Found existing Sparkle EdDSA key in Keychain (account: $ACCOUNT)."
  echo "    Using the existing Keychain key (generate_keys never overwrites a Keychain key automatically)."
  PUB_KEY="$EXISTING_KEYCHAIN_KEY"
else
  echo "==> Generating new Sparkle EdDSA (Ed25519) key pair in macOS Keychain (account: $ACCOUNT)..."
  echo "    macOS Keychain may prompt you to allow 'generate_keys' to save the private key."
  "$GENERATE_KEYS_BIN" --account "$ACCOUNT"
  PUB_KEY="$("$GENERATE_KEYS_BIN" --account "$ACCOUNT" -p | tr -d '[:space:]')"
fi

if ! validate_ed25519_pubkey "$PUB_KEY"; then
  echo "ERROR: Retrieved public key is not a valid 32-byte base64 Ed25519 key: '$PUB_KEY'" >&2
  exit 1
fi

mkdir -p "$(dirname "$PUBKEY_FILE")"
printf '%s\n' "$PUB_KEY" > "$PUBKEY_FILE"

echo ""
echo "================================================================="
echo "Sparkle EdDSA public key saved!"
echo "================================================================="
echo "Public key file : $PUBKEY_FILE"
echo "Public key      : $PUB_KEY"
echo "Keychain account: $ACCOUNT (private key stays ONLY in your macOS Keychain)"
echo ""
echo "IMPORTANT — Back up your PRIVATE key now (never commit it to git!):"
echo "  1. Export to a temporary file outside this repository:"
echo "       \"$GENERATE_KEYS_BIN\" --account \"$ACCOUNT\" -x /tmp/caron-sparkle-private-key.txt"
echo "  2. Copy the contents of /tmp/caron-sparkle-private-key.txt into your password manager"
echo "     (1Password, Bitwarden, Apple Passwords, etc.)."
echo "  3. Delete the temporary file immediately:"
echo "       rm -f /tmp/caron-sparkle-private-key.txt"
echo ""
echo "Next steps:"
echo "  - Commit ONLY packaging/sparkle/public-ed-key.txt to git:"
echo "      git add packaging/sparkle/public-ed-key.txt && git commit -m \"chore(sparkle): add public EdDSA key\""
echo "  - Build your signed 1.0.0 release:"
echo "      Scripts/release.sh --version 1.0.0 --universal"
echo "================================================================="
