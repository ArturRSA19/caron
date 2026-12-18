#!/usr/bin/env bash
set -euo pipefail

# Reproducible release builder for Caron (macOS 14+).
#
# Builds Caron.app in Release mode (with Sparkle.framework embedded), signs it
# with "Developer ID Application" if available (falling back to "Apple Development"
# with a clear Gatekeeper notice), optionally notarizes & staples via xcrun notarytool,
# produces Caron-<version>.zip + Caron-<version>.zip.sha256, and optionally signs a
# Sparkle EdDSA appcast.
#
# Credentials are NEVER read from the repository — only from Keychain profiles or
# environment variables at release time.
#
# Usage:
#   Scripts/release.sh [--version 0.4.0] [--build-number 4] [--universal]
#                      [--skip-notarize] [--allow-adhoc] [--out-dir dist]
#
# Environment variables (all optional):
#   CARON_SIGN_IDENTITY            Explicit codesign identity
#   CARON_NOTARY_PROFILE           Keychain profile created with `xcrun notarytool store-credentials`
#   APPLE_ID                       Apple ID for notarytool (alternative to CARON_NOTARY_PROFILE)
#   APPLE_TEAM_ID                  10-character Apple Team ID (with APPLE_ID)
#   APPLE_APP_SPECIFIC_PASSWORD    App-specific password (with APPLE_ID)
#   CARON_SPARKLE_PUBLIC_KEY       Base64 Ed25519 public key for Info.plist SUPublicEDKey
#   CARON_SPARKLE_FEED_URL         Override appcast URL (default: GitHub Releases latest/download/appcast.xml)
#   CARON_SPARKLE_SIGN             Set to 1 to sign appcast via Sparkle's `sign_update` (uses Keychain or key file)
#   CARON_SPARKLE_PRIVATE_KEY_FILE Optional path to Ed25519 private key file outside this repo
#   CARON_SPARKLE_ACCOUNT          Keychain account name for `sign_update` (default: "ed25519")

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION=""
BUILD_NUMBER=""
UNIVERSAL=0
SKIP_NOTARIZE=0
ALLOW_ADHOC=0
OUT_DIR="$ROOT_DIR/dist"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --build-number) BUILD_NUMBER="$2"; shift 2 ;;
    --universal) UNIVERSAL=1; shift ;;
    --skip-notarize) SKIP_NOTARIZE=1; shift ;;
    --allow-adhoc) ALLOW_ADHOC=1; shift ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'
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
  VERSION="$(sed -nE 's/.*appVersion[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$ROOT_DIR/Sources/CaronApp/AppCoordinator.swift" | head -n 1)"
fi
if [[ -z "$BUILD_NUMBER" ]]; then
  BUILD_NUMBER="$(sed -nE 's/^APP_BUILD="([0-9]+)"/\1/p' "$ROOT_DIR/Scripts/bundle-app.sh" | head -n 1)"
fi
VERSION="${VERSION:-0.4.0}"
BUILD_NUMBER="${BUILD_NUMBER:-4}"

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
if [[ -n "${CARON_SPARKLE_PUBLIC_KEY:-}" ]]; then
  echo "    Sparkle EdDSA key: configured via CARON_SPARKLE_PUBLIC_KEY"
else
  echo "    Sparkle EdDSA key: NOT SET (auto-updates inactive in this build)"
fi

if [[ "$SIGN_MODE" != "developer-id" ]]; then
  echo ""
  echo "NOTE: Building without a 'Developer ID Application' certificate."
  echo "      macOS Gatekeeper will block direct double-click on OTHER Macs until the user"
  echo "      Right-clicks Caron.app -> Open (or System Settings -> Privacy & Security -> Open Anyway)."
  echo ""
fi

# 2. Build and sign Caron.app via bundle-app.sh
BUNDLE_ARGS=(--release --version "$VERSION" --build-number "$BUILD_NUMBER" --out "$STAGE_DIR")
[[ "$UNIVERSAL" -eq 1 ]] && BUNDLE_ARGS+=(--universal)
[[ "$ALLOW_ADHOC" -eq 1 ]] && BUNDLE_ARGS+=(--allow-adhoc)

if [[ -n "$SIGN_IDENTITY" ]]; then
  CARON_SIGN_IDENTITY="$SIGN_IDENTITY" "$ROOT_DIR/Scripts/bundle-app.sh" "${BUNDLE_ARGS[@]}"
else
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
    # Re-zip the stapled app so offline Gatekeeper checks pass without hitting Apple's servers.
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

# 6. Sparkle Appcast (signed if requested & private key available; otherwise template)
PUB_DATE="$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")"
DOWNLOAD_URL="https://github.com/ArturRSA19/caron/releases/download/v${VERSION}/${ZIP_NAME}"
RELEASE_NOTES_URL="https://github.com/ArturRSA19/caron/releases/tag/v${VERSION}"
SIGN_UPDATE_BIN="$ROOT_DIR/.build/artifacts/sparkle/Sparkle/bin/sign_update"

write_appcast() {
  local target_file="$1"
  local ed_sig="$2"
  cat > "$target_file" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Caron Releases</title>
    <link>https://github.com/ArturRSA19/caron/releases</link>
    <description>Signed release feed for Caron — native local-only terminal autocomplete for macOS.</description>
    <language>en</language>
    <item>
      <title>Caron ${VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:version>${BUILD_NUMBER}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <sparkle:releaseNotesLink>${RELEASE_NOTES_URL}</sparkle:releaseNotesLink>
      <enclosure
        url="${DOWNLOAD_URL}"
        length="${ZIP_BYTES}"
        type="application/octet-stream"
        sparkle:edSignature="${ed_sig}" />
    </item>
  </channel>
</rss>
EOF
}

APPCAST_STATUS="template only"
if [[ "${CARON_SPARKLE_SIGN:-0}" -eq 1 && -x "$SIGN_UPDATE_BIN" ]]; then
  echo "==> Signing $ZIP_NAME with Sparkle EdDSA..."
  if [[ -n "${CARON_SPARKLE_PRIVATE_KEY_FILE:-}" ]]; then
    ED_SIG="$("$SIGN_UPDATE_BIN" --ed-key-file "$CARON_SPARKLE_PRIVATE_KEY_FILE" -p "$ZIP_PATH")"
  else
    ED_SIG="$("$SIGN_UPDATE_BIN" --account "${CARON_SPARKLE_ACCOUNT:-ed25519}" -p "$ZIP_PATH")"
  fi
  write_appcast "$OUT_DIR/appcast.xml" "$ED_SIG"
  APPCAST_STATUS="signed ($OUT_DIR/appcast.xml)"
else
  write_appcast "$OUT_DIR/appcast.xml.template" "REPLACE_WITH_SIGN_UPDATE_EDDSA_SIGNATURE"
  APPCAST_STATUS="template ($OUT_DIR/appcast.xml.template)"
fi

echo ""
echo "================================================================="
echo "Caron v${VERSION} release artifacts ready"
echo "================================================================="
echo "Archive       : $ZIP_PATH (${ZIP_BYTES} bytes)"
echo "SHA-256 file  : $SHA_PATH"
echo "SHA-256 value : $SHA256_VALUE"
echo "Signing       : $SIGN_MODE (${SIGN_IDENTITY:-ad-hoc})"
echo "Notarization  : $NOTARIZED"
echo "Appcast       : $APPCAST_STATUS"
echo ""
echo "Next manual steps (nothing was published automatically):"
echo "  1. Update packaging/homebrew/Casks/caron.rb with:"
echo "       version \"${VERSION}\""
echo "       sha256 \"${SHA256_VALUE}\""
echo "  2. If you have a Sparkle EdDSA key, sign the archive:"
echo "       $SIGN_UPDATE_BIN \"$ZIP_PATH\""
echo "     and upload appcast.xml alongside ${ZIP_NAME} and ${ZIP_NAME}.sha256."
echo "================================================================="
