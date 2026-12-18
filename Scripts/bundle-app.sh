#!/usr/bin/env bash
set -euo pipefail

# Packages Caron.app (menu bar app + bundled CLI `caron` + resources + icon)
# and signs it with a fixed "Apple Development" certificate so macOS preserves
# Accessibility permission across rebuilds.
#
# Usage:
#   Scripts/bundle-app.sh [--release] [--universal] [--allow-adhoc]
#
# Environment variables:
#   CARON_SIGN_IDENTITY  Explicit codesign identity (default: auto-detect first "Apple Development" cert)

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="debug"
UNIVERSAL=0
ALLOW_ADHOC=0

for arg in "$@"; do
  case "$arg" in
    --release) CONFIG="release" ;;
    --universal) UNIVERSAL=1 ;;
    --allow-adhoc) ALLOW_ADHOC=1 ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/Caron.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Building Caron ($CONFIG, universal=$UNIVERSAL)..."
cd "$ROOT_DIR"

if [[ "$UNIVERSAL" -eq 1 ]]; then
  swift build -c "$CONFIG" --arch arm64 --arch x86_64
  BIN_DIR="$(swift build -c "$CONFIG" --arch arm64 --arch x86_64 --show-bin-path)"
else
  swift build -c "$CONFIG"
  BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_DIR/CaronApp" "$MACOS_DIR/CaronApp"
cp "$BIN_DIR/caron" "$MACOS_DIR/caron"
chmod +x "$MACOS_DIR/CaronApp" "$MACOS_DIR/caron"

# Copy SwiftPM resource bundles (`Caron_*.bundle`) into Contents/Resources so Bundle.module resolves cleanly.
for bundle in "$BIN_DIR"/Caron_*.bundle; do
  if [[ -d "$bundle" ]]; then
    cp -R "$bundle" "$RESOURCES_DIR/"
  fi
done

# Generate original Caron AppIcon.icns using native CoreGraphics + iconutil.
echo "==> Generating AppIcon.icns..."
swift "$ROOT_DIR/Scripts/generate-icons.swift" "$RESOURCES_DIR/AppIcon.icns"

cat > "$CONTENTS_DIR/Info.plist" <<'EOF'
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
    <string>0.3.0</string>
    <key>CFBundleVersion</key>
    <string>3</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAccessibilityUsageDescription</key>
    <string>Caron uses the macOS Accessibility API locally to find the terminal cursor position in Terminal.app, iTerm2, and enabled experimental terminals so the autocomplete popup appears directly below your cursor.</string>
</dict>
</plist>
EOF

# Determine fixed code-signing identity (prefer "Apple Development" so macOS preserves Accessibility trust).
SIGN_IDENTITY="${CARON_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | grep -m 1 '"Apple Development:' \
    | sed -E 's/.*"([^"]+)".*/\1/' || true)"
fi

if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "==> Signing Caron.app with fixed identity: $SIGN_IDENTITY"
  codesign --force --deep --options runtime --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
else
  echo ""
  echo "WARNING: No 'Apple Development' signing certificate was found in your Keychain." >&2
  echo "Without a fixed certificate, ad-hoc signing changes the app CDHash on every rebuild," >&2
  echo "causing macOS to reset Accessibility permission after each build." >&2
  echo "See README.md ('Development Code Signing') for setup instructions." >&2
  if [[ "$ALLOW_ADHOC" -eq 1 ]]; then
    echo "==> Proceeding with ad-hoc signature (--allow-adhoc was explicitly passed)."
    codesign --force --deep --sign - "$APP_BUNDLE"
  else
    echo "" >&2
    echo "Refusing silent ad-hoc signing. Either:" >&2
    echo "  1. Set CARON_SIGN_IDENTITY=\"Apple Development: Your Name (...)\" (or create one in Xcode), or" >&2
    echo "  2. Pass --allow-adhoc explicitly for a temporary local test bundle." >&2
    exit 2
  fi
fi

echo "==> Bundled successfully: $APP_BUNDLE"
echo "    Launch app  : open \"$APP_BUNDLE\""
echo "    Install hook: \"$MACOS_DIR/caron\" install --shell zsh   # or bash / fish"
