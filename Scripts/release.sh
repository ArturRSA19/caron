#!/usr/bin/env bash
set -euo pipefail

# Reproducible release builder for Caron (macOS 14+).
#
# Builds Caron.app in Release mode (with Sparkle.framework embedded), signs it
# with "Developer ID Application" if available (falling back to "Apple Development"
# with a clear Gatekeeper notice), optionally notarizes & staples via xcrun notarytool,
# produces Caron-<version>.zip + Caron-<version>.zip.sha256, and generates a signed
# Sparkle EdDSA `appcast.xml` via Sparkle's official `generate_appcast`.
#
# Fail-closed safety:
#   By default, this script FAILS if no valid Sparkle EdDSA public key is present in
#   `packaging/sparkle/public-ed-key.txt` (or `CARON_SPARKLE_PUBLIC_KEY`), or if
#   `generate_appcast` cannot sign the release archive with the matching private key.
#   Pass `--allow-unsigned-updates` explicitly ONLY for non-production test builds.
#
# Credentials and private keys are NEVER read from the repository — only from macOS
# Keychain profiles or external environment variables at release time.
#
# Usage:
#   Scripts/release.sh [--version 1.0.0] [--build-number 100] [--universal]
#                      [--skip-notarize] [--allow-adhoc] [--allow-unsigned-updates]
#                      [--out-dir dist] [--archives-dir <dir>]
#
# Environment variables (all optional):
#   CARON_SIGN_IDENTITY            Explicit codesign identity
#   CARON_NOTARY_PROFILE           Keychain profile created with `xcrun notarytool store-credentials`
#   APPLE_ID                       Apple ID for notarytool (alternative to CARON_NOTARY_PROFILE)
#   APPLE_TEAM_ID                  10-character Apple Team ID (with APPLE_ID)
#   APPLE_APP_SPECIFIC_PASSWORD    App-specific password (with APPLE_ID)
#   CARON_SPARKLE_PUBLIC_KEY       Override base64 Ed25519 public key (default: packaging/sparkle/public-ed-key.txt)
#   CARON_SPARKLE_FEED_URL         Override appcast URL embedded in Info.plist
#   CARON_SPARKLE_PRIVATE_KEY_FILE Optional path to Ed25519 private key file outside this repo
#   CARON_SPARKLE_ACCOUNT          Keychain account name for `generate_appcast` (default: "ed25519")

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION=""
BUILD_NUMBER=""
UNIVERSAL=0
SKIP_NOTARIZE=0
ALLOW_ADHOC=0
ALLOW_UNSIGNED_UPDATES=0
OUT_DIR="$ROOT_DIR/dist"
ARCHIVES_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --build-number) BUILD_NUMBER="$2"; shift 2 ;;
    --universal) UNIVERSAL=1; shift ;;
    --skip-notarize) SKIP_NOTARIZE=1; shift ;;
    --allow-adhoc) ALLOW_ADHOC=1; shift ;;
    --allow-unsigned-updates) ALLOW_UNSIGNED_UPDATES=1; shift ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --archives-dir) ARCHIVES_DIR="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,37p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

# Default version/build from source constants for reproducibility.
if [[ -z "$VERSION" ]]; then
  VERSION="$(sed -nE 's/.*let[[:space:]]+version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$ROOT_DIR/Sources/ShellIntegration/CaronDoctor.swift" | head -n 1)"
fi
if [[ -z "$BUILD_NUMBER" ]]; then
  BUILD_NUMBER="$(sed -nE 's/^APP_BUILD="([0-9]+)"/\1/p' "$ROOT_DIR/Scripts/bundle-app.sh" | head -n 1)"
fi
VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-100}"

# 0. Fail-closed Sparkle EdDSA public key pre-flight check (before spending time building!)
SPARKLE_PUBKEY_FILE="$ROOT_DIR/packaging/sparkle/public-ed-key.txt"
SPARKLE_PUBLIC_KEY="${CARON_SPARKLE_PUBLIC_KEY:-}"
SPARKLE_KEY_SOURCE="env (CARON_SPARKLE_PUBLIC_KEY)"
if [[ -z "$SPARKLE_PUBLIC_KEY" && -f "$SPARKLE_PUBKEY_FILE" ]]; then
  SPARKLE_PUBLIC_KEY="$(grep -vE '^[[:space:]]*(#|$)' "$SPARKLE_PUBKEY_FILE" | head -n 1 | tr -d '[:space:]' || true)"
  SPARKLE_KEY_SOURCE="packaging/sparkle/public-ed-key.txt"
fi

if [[ -n "$SPARKLE_PUBLIC_KEY" ]]; then
  PUB_BYTES="$(printf '%s' "$SPARKLE_PUBLIC_KEY" | base64 -d 2>/dev/null | wc -c | tr -d ' ')" || PUB_BYTES=0
  if [[ "$PUB_BYTES" != "32" ]]; then
    echo "ERROR: Sparkle public key from $SPARKLE_KEY_SOURCE is invalid (expected 32 decoded bytes, got $PUB_BYTES)." >&2
    exit 1
  fi
elif [[ "$ALLOW_UNSIGNED_UPDATES" -eq 0 ]]; then
  echo "ERROR: No Sparkle EdDSA public key found in packaging/sparkle/public-ed-key.txt (or CARON_SPARKLE_PUBLIC_KEY)." >&2
  echo "Refusing to build a release without signed auto-updates." >&2
  echo "" >&2
  echo "Fix:" >&2
  echo "  1. Run 'Scripts/sparkle-setup-keys.sh' once to generate your EdDSA key pair and save" >&2
  echo "     the public key to packaging/sparkle/public-ed-key.txt, OR" >&2
  echo "  2. Pass '--allow-unsigned-updates' explicitly for a non-production test build." >&2
  exit 3
fi

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/caron-release.XXXXXX")"
cleanup() {
  rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

mkdir -p "$OUT_DIR"

# 1. Select signing identity: explicit -> Developer ID Application -> Apple Development -> (optional ad-hoc)
SIGN_IDENTITY="${CARON_SIGN_IDENTITY:-}"
SIGN_MODE="unknown"

if [[ -n "$SIGN_IDENTITY" ]]; then
  if [[ "$SIGN_IDENTITY" == *"Developer ID Application"* ]]; then
    SIGN_MODE="developer-id"
  elif [[ "$SIGN_IDENTITY" == *"Apple Development"* ]]; then
    SIGN_MODE="apple-development"
  else
    SIGN_MODE="custom"
  fi
else
  DEV_ID="$(security find-identity -v -p codesigning 2>/dev/null \
    | grep -m 1 '"Developer ID Application:' \
    | sed -E 's/.*"([^"]+)".*/\1/' || true)"
  if [[ -n "$DEV_ID" ]]; then
    SIGN_IDENTITY="$DEV_ID"
    SIGN_MODE="developer-id"
  else
    APPLE_DEV="$(security find-identity -v -p codesigning 2>/dev/null \
      | grep -m 1 '"Apple Development:' \
      | sed -E 's/.*"([^"]+)".*/\1/' || true)"
    if [[ -n "$APPLE_DEV" ]]; then
      SIGN_IDENTITY="$APPLE_DEV"
      SIGN_MODE="apple-development"
    elif [[ "$ALLOW_ADHOC" -eq 1 ]]; then
      SIGN_IDENTITY=""
      SIGN_MODE="adhoc"
    else
      echo "ERROR: No 'Developer ID Application' or 'Apple Development' certificate found in Keychain." >&2
      echo "Pass --allow-adhoc only for unsigned local smoke tests." >&2
      exit 2
    fi
  fi
fi

echo "==> Caron Release Build v${VERSION} (build ${BUILD_NUMBER})"
echo "    Output directory : $OUT_DIR"
echo "    Universal binary : $([[ "$UNIVERSAL" -eq 1 ]] && echo "yes (arm64 + x86_64)" || echo "no (host arch)")"
echo "    Signing mode     : $SIGN_MODE (${SIGN_IDENTITY:-ad-hoc})"
if [[ -n "$SPARKLE_PUBLIC_KEY" ]]; then
  echo "    Sparkle EdDSA key: configured via $SPARKLE_KEY_SOURCE"
else
  echo "    Sparkle EdDSA key: DISABLED (--allow-unsigned-updates was explicitly passed)"
fi

if [[ "$SIGN_MODE" != "developer-id" ]]; then
  echo ""
  echo "NOTE: Building without a 'Developer ID Application' certificate."
  echo "      macOS Gatekeeper will require first-time users on OTHER Macs to open"
  echo "      System Settings -> Privacy & Security -> Open Anyway (once per install)."
  echo ""
fi

# 2. Build and sign Caron.app via bundle-app.sh
BUNDLE_ARGS=(--release --version "$VERSION" --build-number "$BUILD_NUMBER" --out "$STAGE_DIR")
[[ "$UNIVERSAL" -eq 1 ]] && BUNDLE_ARGS+=(--universal)
[[ "$ALLOW_ADHOC" -eq 1 ]] && BUNDLE_ARGS+=(--allow-adhoc)

if [[ -n "$SIGN_IDENTITY" ]]; then
  CARON_SIGN_IDENTITY="$SIGN_IDENTITY" CARON_SPARKLE_PUBLIC_KEY="$SPARKLE_PUBLIC_KEY" \
    "$ROOT_DIR/Scripts/bundle-app.sh" "${BUNDLE_ARGS[@]}"
else
  CARON_SPARKLE_PUBLIC_KEY="$SPARKLE_PUBLIC_KEY" \
    "$ROOT_DIR/Scripts/bundle-app.sh" "${BUNDLE_ARGS[@]}"
fi

APP_BUNDLE="$STAGE_DIR/Caron.app"

echo "==> Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

ZIP_NAME="Caron-${VERSION}.zip"
ZIP_PATH="$OUT_DIR/$ZIP_NAME"
SHA_PATH="$OUT_DIR/${ZIP_NAME}.sha256"

# 3. Zip Caron.app using ditto (preserves macOS symlinks, frameworks, and bundle metadata)
echo "==> Archiving $ZIP_NAME..."
rm -f "$ZIP_PATH" "$SHA_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

# 4. Optional Apple Notarization + Stapling (only with Developer ID Application)
NOTARIZED="no"
if [[ "$SIGN_MODE" == "developer-id" && "$SKIP_NOTARIZE" -eq 0 ]]; then
  NOTARY_ARGS=()
  if [[ -n "${CARON_NOTARY_PROFILE:-}" ]]; then
    NOTARY_ARGS=(--keychain-profile "$CARON_NOTARY_PROFILE")
  elif [[ -n "${APPLE_ID:-}" && -n "${APPLE_TEAM_ID:-}" && -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" ]]; then
    NOTARY_ARGS=(--apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_SPECIFIC_PASSWORD")
  fi

  if [[ ${#NOTARY_ARGS[@]} -gt 0 ]]; then
    echo "==> Submitting $ZIP_NAME to Apple notarytool..."
    xcrun notarytool submit "$ZIP_PATH" "${NOTARY_ARGS[@]}" --wait
    echo "==> Stapling notarization ticket to Caron.app..."
    xcrun stapler staple "$APP_BUNDLE"
    xcrun stapler validate "$APP_BUNDLE"
    rm -f "$ZIP_PATH"
    ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"
    NOTARIZED="yes"
  else
    echo "==> Developer ID signed, but no notarytool credentials provided."
    echo "    Set CARON_NOTARY_PROFILE (from 'xcrun notarytool store-credentials') or APPLE_ID/APPLE_TEAM_ID/APPLE_APP_SPECIFIC_PASSWORD."
    NOTARIZED="skipped (no credentials)"
  fi
elif [[ "$SIGN_MODE" != "developer-id" ]]; then
  NOTARIZED="skipped (requires Developer ID Application certificate)"
else
  NOTARIZED="skipped (--skip-notarize)"
fi

# 5. Compute SHA-256 checksum (compatible with `shasum -a 256 -c`)
echo "==> Generating SHA-256 checksum..."
(cd "$OUT_DIR" && shasum -a 256 "$ZIP_NAME") > "$SHA_PATH"
SHA256_VALUE="$(awk '{print $1}' "$SHA_PATH")"
ZIP_BYTES="$(stat -f %z "$ZIP_PATH")"

# 6. Generate EdDSA-signed Sparkle appcast.xml via official `generate_appcast`
DOWNLOAD_URL_PREFIX="https://github.com/ArturRSA19/caron/releases/download/v${VERSION}/"
RELEASE_NOTES_URL="https://github.com/ArturRSA19/caron/releases/tag/v${VERSION}"
GENERATE_APPCAST_BIN="$ROOT_DIR/.build/artifacts/sparkle/Sparkle/bin/generate_appcast"
APPCAST_OUT="$OUT_DIR/appcast.xml"
APPCAST_STATUS="skipped (--allow-unsigned-updates)"

if [[ "$ALLOW_UNSIGNED_UPDATES" -eq 0 ]]; then
  if [[ ! -x "$GENERATE_APPCAST_BIN" ]]; then
    echo "ERROR: Sparkle generate_appcast not found at $GENERATE_APPCAST_BIN" >&2
    exit 4
  fi

  # Stage archives into a clean local directory so generate_appcast signs this release cleanly.
  if [[ -z "$ARCHIVES_DIR" ]]; then
    ARCHIVES_DIR="$STAGE_DIR/appcast-archives"
  fi
  mkdir -p "$ARCHIVES_DIR"
  cp -f "$ZIP_PATH" "$ARCHIVES_DIR/$ZIP_NAME"

  APPCAST_KEY_ARGS=()
  if [[ -n "${CARON_SPARKLE_PRIVATE_KEY_FILE:-}" ]]; then
    if [[ ! -r "$CARON_SPARKLE_PRIVATE_KEY_FILE" ]]; then
      echo "ERROR: CARON_SPARKLE_PRIVATE_KEY_FILE is not readable: $CARON_SPARKLE_PRIVATE_KEY_FILE" >&2
      exit 4
    fi
    APPCAST_KEY_ARGS=(--ed-key-file "$CARON_SPARKLE_PRIVATE_KEY_FILE")
  else
    APPCAST_KEY_ARGS=(--account "${CARON_SPARKLE_ACCOUNT:-ed25519}")
  fi

  echo "==> Generating EdDSA-signed appcast.xml via Sparkle generate_appcast..."
  rm -f "$APPCAST_OUT"
  if ! "$GENERATE_APPCAST_BIN" \
    "${APPCAST_KEY_ARGS[@]}" \
    --download-url-prefix "$DOWNLOAD_URL_PREFIX" \
    --full-release-notes-url "$RELEASE_NOTES_URL" \
    --link "https://github.com/ArturRSA19/caron" \
    -o "$APPCAST_OUT" \
    "$ARCHIVES_DIR"
  then
    echo "" >&2
    echo "ERROR: Sparkle generate_appcast failed to sign $ZIP_NAME." >&2
    echo "Ensure your EdDSA private key is present in macOS Keychain (run 'Scripts/sparkle-setup-keys.sh')" >&2
    echo "or pass CARON_SPARKLE_PRIVATE_KEY_FILE=/path/to/private-key.txt." >&2
    exit 4
  fi

  # Verify the resulting appcast actually contains a valid EdDSA signature for this archive.
  if ! grep -q 'sparkle:edSignature="' "$APPCAST_OUT" || ! grep -q "$ZIP_NAME" "$APPCAST_OUT"; then
    echo "ERROR: Generated $APPCAST_OUT is missing sparkle:edSignature or $ZIP_NAME." >&2
    exit 4
  fi
  APPCAST_STATUS="signed ($APPCAST_OUT)"
else
  echo ""
  echo "WARNING: Skipping Sparkle appcast signing (--allow-unsigned-updates). Do NOT publish this build." >&2
fi

echo ""
echo "================================================================="
echo "Caron v${VERSION} (build ${BUILD_NUMBER}) release artifacts ready"
echo "================================================================="
echo "Archive       : $ZIP_PATH (${ZIP_BYTES} bytes)"
echo "SHA-256 file  : $SHA_PATH"
echo "SHA-256 value : $SHA256_VALUE"
echo "Signing       : $SIGN_MODE (${SIGN_IDENTITY:-ad-hoc})"
echo "Notarization  : $NOTARIZED"
echo "Appcast       : $APPCAST_STATUS"
echo ""
echo "Files to attach to GitHub Release v${VERSION} (nothing was published automatically):"
echo "  - $ZIP_PATH"
echo "  - $SHA_PATH"
if [[ "$ALLOW_UNSIGNED_UPDATES" -eq 0 ]]; then
  echo "  - $APPCAST_OUT"
fi
echo ""
echo "Update packaging/homebrew/Casks/caron.rb (when publishing the tap):"
echo "  version \"${VERSION}\""
echo "  sha256 \"${SHA256_VALUE}\""
echo "================================================================="
