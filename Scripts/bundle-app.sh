#!/usr/bin/env bash
set -euo pipefail

# Packages Caron.app (menu bar app + bundled CLI `caron` + Sparkle.framework + resources + icon)
# and signs it with a fixed "Apple Development" (or explicit Developer ID) certificate so macOS
# preserves Accessibility permission across rebuilds.
#
# Usage:
#   Scripts/bundle-app.sh [--release] [--universal] [--allow-adhoc] [--skip-sign]
#                         [--version <semver>] [--build-number <n>] [--out <dir>]
#
# Environment variables:
#   CARON_SIGN_IDENTITY       Explicit codesign identity (default: auto-detect first "Apple Development" cert)
#   CARON_SIGN_TIMESTAMP      Set to 1 to pass --timestamp (auto-enabled for "Developer ID Application")
#   CARON_SPARKLE_PUBLIC_KEY  Base64 Ed25519 public key override (default: reads packaging/sparkle/public-ed-key.txt)
#   CARON_SPARKLE_FEED_URL    Sparkle appcast URL (default: GitHub Releases latest appcast.xml)

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="debug"
UNIVERSAL=0
ALLOW_ADHOC=0
SKIP_SIGN=0
BUILD_DIR="$ROOT_DIR/build"
APP_VERSION="1.0.0"
APP_BUILD="100"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --release) CONFIG="release"; shift ;;
    --universal) UNIVERSAL=1; shift ;;
    --allow-adhoc) ALLOW_ADHOC=1; shift ;;
    --skip-sign) SKIP_SIGN=1; shift ;;
    --version) APP_VERSION="$2"; shift 2 ;;
    --build-number) APP_BUILD="$2"; shift 2 ;;
    --out) BUILD_DIR="$2"; shift 2 ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

APP_BUNDLE="$BUILD_DIR/Caron.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

SPARKLE_FEED_URL="${CARON_SPARKLE_FEED_URL:-https://github.com/ArturRSA19/caron/releases/latest/download/appcast.xml}"
SPARKLE_PUBKEY_FILE="$ROOT_DIR/packaging/sparkle/public-ed-key.txt"
SPARKLE_PUBLIC_KEY="${CARON_SPARKLE_PUBLIC_KEY:-}"
if [[ -z "$SPARKLE_PUBLIC_KEY" && -f "$SPARKLE_PUBKEY_FILE" ]]; then
  SPARKLE_PUBLIC_KEY="$(grep -vE '^[[:space:]]*(#|$)' "$SPARKLE_PUBKEY_FILE" | head -n 1 | tr -d '[:space:]' || true)"
fi
if [[ -n "$SPARKLE_PUBLIC_KEY" ]]; then
  PUB_BYTES="$(printf '%s' "$SPARKLE_PUBLIC_KEY" | base64 -d 2>/dev/null | wc -c | tr -d ' ')" || PUB_BYTES=0
  if [[ "$PUB_BYTES" != "32" ]]; then
    echo "ERROR: Invalid Sparkle EdDSA public key (expected 32 decoded bytes, got $PUB_BYTES)." >&2
    exit 1
  fi
fi

echo "==> Building Caron v$APP_VERSION (build $APP_BUILD, config=$CONFIG, universal=$UNIVERSAL)..."
cd "$ROOT_DIR"

if [[ "$UNIVERSAL" -eq 1 ]]; then
  swift build -c "$CONFIG" --arch arm64 --arch x86_64
  BIN_DIR="$(swift build -c "$CONFIG" --arch arm64 --arch x86_64 --show-bin-path)"
else
  swift build -c "$CONFIG"
  BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$FRAMEWORKS_DIR" "$RESOURCES_DIR"

cp "$BIN_DIR/CaronApp" "$MACOS_DIR/CaronApp"
cp "$BIN_DIR/caron" "$MACOS_DIR/caron"
chmod +x "$MACOS_DIR/CaronApp" "$MACOS_DIR/caron"

# Embed Sparkle.framework into Contents/Frameworks/ (preserving symlinks with ditto)
SPARKLE_SRC=""
for candidate in \
  "$BIN_DIR/Sparkle.framework" \
  "$ROOT_DIR/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" \
  "$ROOT_DIR/.build/artifacts/sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
do
  if [[ -d "$candidate" ]]; then
    SPARKLE_SRC="$candidate"
    break
  fi
done

if [[ -n "$SPARKLE_SRC" ]]; then
  echo "==> Embedding Sparkle.framework from $SPARKLE_SRC"
  ditto "$SPARKLE_SRC" "$FRAMEWORKS_DIR/Sparkle.framework"
else
  echo "ERROR: Sparkle.framework not found in $BIN_DIR or .build/artifacts" >&2
  exit 1
fi

# Ensure CaronApp resolves @rpath/Sparkle.framework from Contents/Frameworks and strip build-tree rpaths.
if ! otool -l "$MACOS_DIR/CaronApp" | grep -q "@executable_path/../Frameworks"; then
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$MACOS_DIR/CaronApp"
fi
while IFS= read -r rpath_entry; do
  if [[ "$rpath_entry" == *".build/"* ]]; then
    install_name_tool -delete_rpath "$rpath_entry" "$MACOS_DIR/CaronApp" 2>/dev/null || true
  fi
done < <(otool -l "$MACOS_DIR/CaronApp" | awk '/cmd LC_RPATH/{getline; getline; print $2}')

# Copy SwiftPM resource bundles (`Caron_*.bundle`) into Contents/Resources so Bundle.module resolves cleanly.
for bundle in "$BIN_DIR"/Caron_*.bundle; do
  if [[ -d "$bundle" ]]; then
    cp -R "$bundle" "$RESOURCES_DIR/"
  fi
done

# Generate original Caron AppIcon.icns using native CoreGraphics + iconutil.
echo "==> Generating AppIcon.icns..."
swift "$ROOT_DIR/Scripts/generate-icons.swift" "$RESOURCES_DIR/AppIcon.icns"

SPARKLE_KEY_XML=""
if [[ -n "$SPARKLE_PUBLIC_KEY" ]]; then
  SPARKLE_KEY_XML="    <key>SUPublicEDKey</key>
    <string>${SPARKLE_PUBLIC_KEY}</string>"
fi

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>CaronApp</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>dev.caron.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Caron</string>
    <key>CFBundleDisplayName</key>
    <string>Caron</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAccessibilityUsageDescription</key>
    <string>Caron uses the macOS Accessibility API locally to find the terminal cursor position in Terminal.app, iTerm2, and enabled experimental terminals so the autocomplete popup appears directly below your cursor.</string>
    <key>SUFeedURL</key>
    <string>${SPARKLE_FEED_URL}</string>
    <key>SUEnableAutomaticChecks</key>
    <false/>
    <key>SUAllowsAutomaticUpdates</key>
    <false/>
    <key>SUEnableSystemProfileInfoSent</key>
    <false/>
${SPARKLE_KEY_XML}
</dict>
</plist>
EOF

# Remove quarantine / Finder extended attributes before signing.
xattr -cr "$APP_BUNDLE" 2>/dev/null || true

sign_bundle_inside_out() {
  local identity="$1"
  local use_runtime="$2"
  local use_timestamp="$3"
  local -a flags=(--force --sign "$identity")
  if [[ "$use_runtime" -eq 1 ]]; then
    flags+=(--options runtime)
  fi
  if [[ "$use_timestamp" -eq 1 ]]; then
    flags+=(--timestamp)
  fi

  local sparkle_v="$FRAMEWORKS_DIR/Sparkle.framework/Versions/B"
  if [[ -d "$sparkle_v" ]]; then
    [[ -d "$sparkle_v/XPCServices/Installer.xpc" ]] && codesign "${flags[@]}" "$sparkle_v/XPCServices/Installer.xpc"
    [[ -d "$sparkle_v/XPCServices/Downloader.xpc" ]] && codesign "${flags[@]}" "$sparkle_v/XPCServices/Downloader.xpc"
    [[ -f "$sparkle_v/Autoupdate" ]] && codesign "${flags[@]}" "$sparkle_v/Autoupdate"
    [[ -d "$sparkle_v/Updater.app" ]] && codesign "${flags[@]}" "$sparkle_v/Updater.app"
    codesign "${flags[@]}" "$FRAMEWORKS_DIR/Sparkle.framework"
  fi

  codesign "${flags[@]}" "$MACOS_DIR/caron"
  codesign "${flags[@]}" "$APP_BUNDLE"
}

if [[ "$SKIP_SIGN" -eq 1 ]]; then
  echo "==> Skipping code signing (--skip-sign)."
else
  # Determine fixed code-signing identity (prefer "Apple Development" so macOS preserves Accessibility trust).
  SIGN_IDENTITY="${CARON_SIGN_IDENTITY:-}"
  if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
      | grep -m 1 '"Apple Development:' \
      | sed -E 's/.*"([^"]+)".*/\1/' || true)"
  fi

  if [[ "$SIGN_IDENTITY" == "-" && "$ALLOW_ADHOC" -eq 1 ]]; then
    echo "==> Signing Caron.app ad-hoc (explicit '-' + --allow-adhoc)."
    sign_bundle_inside_out "-" 0 0
  elif [[ -n "$SIGN_IDENTITY" ]]; then
    USE_TIMESTAMP="${CARON_SIGN_TIMESTAMP:-0}"
    if [[ "$SIGN_IDENTITY" == *"Developer ID Application"* ]]; then
      USE_TIMESTAMP=1
    fi
    echo "==> Signing Caron.app (inside-out) with identity: $SIGN_IDENTITY"
    sign_bundle_inside_out "$SIGN_IDENTITY" 1 "$USE_TIMESTAMP"
  else
    echo ""
    echo "WARNING: No 'Apple Development' signing certificate was found in your Keychain." >&2
    echo "Without a fixed certificate, ad-hoc signing changes the app CDHash on every rebuild," >&2
    echo "causing macOS to reset Accessibility permission after each build." >&2
    echo "See README.md ('Development Code Signing') for setup instructions." >&2
    if [[ "$ALLOW_ADHOC" -eq 1 ]]; then
      echo "==> Proceeding with ad-hoc signature (--allow-adhoc was explicitly passed)."
      sign_bundle_inside_out "-" 0 0
    else
      echo "" >&2
      echo "Refusing silent ad-hoc signing. Either:" >&2
      echo "  1. Set CARON_SIGN_IDENTITY=\"Apple Development: Your Name (...)\" (or create one in Xcode), or" >&2
      echo "  2. Pass --allow-adhoc explicitly for a temporary local test bundle." >&2
      exit 2
    fi
  fi
fi

echo "==> Bundled successfully: $APP_BUNDLE"
echo "    Launch app  : open \"$APP_BUNDLE\""
echo "    Install hook: \"$MACOS_DIR/caron\" install --shell zsh   # or bash / fish"
