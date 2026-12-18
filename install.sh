#!/usr/bin/env bash
set -euo pipefail

# Caron Installer & Uninstaller for macOS 14+
# MIT License — https://github.com/ArturRSA19/caron
#
# Installs Caron.app from a verified GitHub Release (SHA-256 checked) into /Applications
# and runs `caron install` (with config backup, snippet preview, and user confirmation).
# Also provides `--uninstall` for complete cleanup (app, ~/.config/caron, preferences,
# and shell config blocks).
#
# Usage:
#   ./install.sh [--version v0.4.0] [--shell zsh|bash|fish] [--yes]
#   ./install.sh --uninstall [--yes]
#   curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash

REPO="ArturRSA19/caron"
INSTALL_DIR="${CARON_INSTALL_DIR:-/Applications}"
APP_DEST="$INSTALL_DIR/Caron.app"
REQUESTED_VERSION=""
REQUESTED_SHELL=""
AUTO_YES=0
UNINSTALL_MODE=0

print_usage() {
  cat <<'EOF'
Caron Installer & Uninstaller (macOS 14+, MIT License)

Usage:
  install.sh [options]

Options:
  --version <ver>        Install a specific release tag (e.g. v0.4.0 or 0.4.0). Default: latest GitHub release.
  --shell <shell>        Shell hook to configure (zsh, bash, or fish). Default: detected from $SHELL.
  --uninstall            Completely remove Caron.app, shell hooks (with backups), ~/.config/caron, and preferences.
  --yes, -y              Skip confirmation prompts.
  -h, --help             Show this help message.

Examples:
  curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash
  ./install.sh --version v0.4.0 --shell zsh
  ./install.sh --uninstall
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) REQUESTED_VERSION="$2"; shift 2 ;;
    --shell|-s) REQUESTED_SHELL="$2"; shift 2 ;;
    --uninstall) UNINSTALL_MODE=1; shift ;;
    --yes|-y) AUTO_YES=1; shift ;;
    -h|--help) print_usage; exit 0 ;;
    *)
      echo "Unknown option: $1" >&2
      print_usage >&2
      exit 1
      ;;
  esac
done

confirm_prompt() {
  local prompt="$1"
  if [[ "$AUTO_YES" -eq 1 ]]; then
    return 0
  fi
  local answer=""
  if [[ -t 0 ]]; then
    printf "%s [y/N]: " "$prompt"
    read -r answer || true
  elif [[ -r /dev/tty ]]; then
    printf "%s [y/N]: " "$prompt" > /dev/tty
    read -r answer < /dev/tty || true
  else
    echo "Non-interactive shell without --yes; aborting safely." >&2
    return 1
  fi
  case "$answer" in
    y|Y|yes|YES|Yes) return 0 ;;
    *) return 1 ;;
  esac
}

# Remove Caron managed block from a shell config file (creating a timestamped backup first).
strip_managed_block() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  grep -q "# >>> caron initialize >>>" "$file" 2>/dev/null || return 0

  local ts backup tmp
  ts="$(date +%Y%m%d-%H%M%S)"
  backup="${file}.caron-backup-${ts}"
  cp -p "$file" "$backup"

  tmp="$(mktemp "${TMPDIR:-/tmp}/caron-clean.XXXXXX")"
  awk '
    /# >>> caron initialize >>>/ { skip=1; next }
    /# <<< caron initialize <<</ { skip=0; next }
    !skip { print }
  ' "$file" > "$tmp"
  mv "$tmp" "$file"
  echo "  Removed Caron block from $file (backup: $backup)"
}

quit_running_app() {
  # Do not terminate a live Caron instance during isolated test runs pointing outside /Applications.
  if [[ "$INSTALL_DIR" != "/Applications" ]]; then
    return 0
  fi
  if pgrep -x "CaronApp" >/dev/null 2>&1; then
    echo "==> Stopping running Caron app..."
    osascript -e 'tell application id "dev.caron.app" to quit' >/dev/null 2>&1 || true
    sleep 0.5
    pkill -x "CaronApp" >/dev/null 2>&1 || true
  fi
}

# MARK: - Complete Uninstall Path

run_uninstall() {
  echo "Caron Complete Uninstaller"
  echo "--------------------------"
  echo "This will remove:"
  echo "  - Shell integration blocks in ~/.zshrc, ~/.bashrc, ~/.bash_profile, ~/.config/fish/config.fish (backups created first)"
  echo "  - $HOME/.config/caron"
  echo "  - $HOME/Library/Application Support/Caron (preferences, custom themes, local usage history)"
  echo "  - $HOME/Library/Preferences/dev.caron.app.plist"
  echo "  - $HOME/Library/Caches/dev.caron.app"
  echo "  - $APP_DEST"
  echo ""

  if ! confirm_prompt "Proceed with complete Caron uninstall?"; then
    echo "Uninstall cancelled. Nothing was modified."
    exit 0
  fi

  quit_running_app

  # 1. Prefer `caron uninstall` when available (handles standard config files & backups)
  local caron_cli=""
  for candidate in \
    "$APP_DEST/Contents/MacOS/caron" \
    "$HOME/.config/caron/bin/caron" \
    "$(command -v caron 2>/dev/null || true)"
  do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      caron_cli="$candidate"
      break
    fi
  done

  if [[ -n "$caron_cli" ]]; then
    echo "==> Removing shell hooks via caron uninstall..."
    "$caron_cli" uninstall || true
    if [[ -f "$HOME/.bash_profile" ]] && grep -q "# >>> caron initialize >>>" "$HOME/.bash_profile" 2>/dev/null; then
      "$caron_cli" uninstall --shell bash --rc-file "$HOME/.bash_profile" || true
    fi
  fi

  # 2. Pure-shell fallback cleanup (covers missing binary or custom ~/.bash_profile)
  echo "==> Checking remaining shell configuration files..."
  for rc in \
    "$HOME/.zshrc" \
    "$HOME/.bashrc" \
    "$HOME/.bash_profile" \
    "${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish"
  do
    strip_managed_block "$rc"
  done

  # 3. Remove Caron directories, preferences, caches, and app bundle
  echo "==> Removing Caron files and preferences..."
  rm -rf \
    "$HOME/.config/caron" \
    "$HOME/Library/Application Support/Caron" \
    "$HOME/Library/Preferences/dev.caron.app.plist" \
    "$HOME/Library/Caches/dev.caron.app"

  if [[ -d "$APP_DEST" ]]; then
    if [[ -w "$INSTALL_DIR" ]]; then
      rm -rf "$APP_DEST"
    else
      echo "==> Removing $APP_DEST requires administrator privileges..."
      sudo rm -rf "$APP_DEST"
    fi
    echo "  Removed $APP_DEST"
  fi

  echo ""
  echo "Caron has been completely uninstalled."
  echo "Open a new terminal window to clear any loaded hooks from existing shell sessions."
  echo "Optional: remove Caron from System Settings -> Privacy & Security -> Accessibility."
}

if [[ "$UNINSTALL_MODE" -eq 1 ]]; then
  run_uninstall
  exit 0
fi

# MARK: - Install Path

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: Caron is a native macOS application (macOS 14+ required)." >&2
  exit 1
fi

MACOS_VER="$(sw_vers -productVersion)"
MACOS_MAJOR="${MACOS_VER%%.*}"
if [[ -z "$MACOS_MAJOR" || "$MACOS_MAJOR" -lt 14 ]]; then
  echo "ERROR: Caron requires macOS 14.0 (Sonoma) or newer; detected macOS $MACOS_VER." >&2
  exit 1
fi

TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/caron-install.XXXXXX")"
cleanup() {
  rm -rf "$TMP_WORK"
}
trap cleanup EXIT

ZIP_FILE=""
SHA_FILE=""

if [[ -n "${CARON_ARCHIVE_PATH:-}" ]]; then
  # Local archive mode (for offline installation or automated testing).
  ZIP_FILE="$CARON_ARCHIVE_PATH"
  SHA_FILE="${CARON_SHA256_PATH:-${CARON_ARCHIVE_PATH}.sha256}"
  if [[ ! -f "$ZIP_FILE" ]]; then
    echo "ERROR: Local archive not found: $ZIP_FILE" >&2
    exit 1
  fi
  if [[ ! -f "$SHA_FILE" ]]; then
    echo "ERROR: SHA-256 checksum file not found: $SHA_FILE" >&2
    exit 1
  fi
  echo "==> Using local archive: $ZIP_FILE"
else
  TAG="$REQUESTED_VERSION"
  if [[ -z "$TAG" ]]; then
    echo "==> Fetching latest Caron release from GitHub..."
    API_JSON="$(curl -fsSL -H "Accept: application/vnd.github+json" "https://api.github.com/repos/${REPO}/releases/latest")"
    TAG="$(printf '%s\n' "$API_JSON" | sed -nE 's/^[[:space:]]*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)"
    if [[ -z "$TAG" ]]; then
      echo "ERROR: Could not determine latest release tag from GitHub." >&2
      echo "Pass --version v0.4.0 explicitly or check https://github.com/${REPO}/releases." >&2
      exit 1
    fi
  fi

  # Normalize tag (v0.4.0) and version (0.4.0)
  if [[ "$TAG" != v* ]]; then
    TAG="v${TAG}"
  fi
  VERSION="${TAG#v}"

  ASSET_NAME="Caron-${VERSION}.zip"
  BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
  ZIP_FILE="$TMP_WORK/$ASSET_NAME"
  SHA_FILE="$TMP_WORK/${ASSET_NAME}.sha256"

  echo "==> Downloading Caron ${TAG}..."
  curl -fL --progress-bar -o "$ZIP_FILE" "${BASE_URL}/${ASSET_NAME}"
  echo "==> Downloading SHA-256 checksum..."
  curl -fsSL -o "$SHA_FILE" "${BASE_URL}/${ASSET_NAME}.sha256"
fi

# Verify SHA-256 strictly before extracting anything.
echo "==> Verifying SHA-256 checksum..."
EXPECTED_SHA="$(awk 'NR==1 {print tolower($1)}' "$SHA_FILE")"
if [[ ! "$EXPECTED_SHA" =~ ^[0-9a-f]{64}$ ]]; then
  echo "ERROR: Invalid SHA-256 checksum file format in $SHA_FILE" >&2
  exit 1
fi
ACTUAL_SHA="$(shasum -a 256 "$ZIP_FILE" | awk '{print tolower($1)}')"
if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
  echo "ERROR: SHA-256 checksum mismatch!" >&2
  echo "  Expected: $EXPECTED_SHA" >&2
  echo "  Actual  : $ACTUAL_SHA" >&2
  echo "Aborting installation for security." >&2
  exit 1
fi
echo "    SHA-256 verified: $ACTUAL_SHA"

echo "==> Extracting Caron.app..."
EXTRACT_DIR="$TMP_WORK/extracted"
mkdir -p "$EXTRACT_DIR"
ditto -xk "$ZIP_FILE" "$EXTRACT_DIR"

EXTRACTED_APP="$EXTRACT_DIR/Caron.app"
if [[ ! -d "$EXTRACTED_APP" ]]; then
  echo "ERROR: Caron.app not found inside archive." >&2
  exit 1
fi

quit_running_app

echo "==> Installing Caron.app to $APP_DEST..."
mkdir -p "$INSTALL_DIR" 2>/dev/null || sudo mkdir -p "$INSTALL_DIR"
if [[ -w "$INSTALL_DIR" ]]; then
  rm -rf "$APP_DEST"
  ditto "$EXTRACTED_APP" "$APP_DEST"
else
  echo "    Installing to $INSTALL_DIR requires administrator privileges..."
  sudo rm -rf "$APP_DEST"
  sudo ditto "$EXTRACTED_APP" "$APP_DEST"
fi

# Check Gatekeeper notarization status so we can give clear guidance when unnotarized.
IS_NOTARIZED=1
if ! spctl -a -vv "$APP_DEST" >/dev/null 2>&1; then
  IS_NOTARIZED=0
fi

# Run `caron install` (preserving its backup, preview, and confirmation prompt).
CARON_BIN="$APP_DEST/Contents/MacOS/caron"
if [[ -x "$CARON_BIN" ]]; then
  echo ""
  echo "==> Running Caron shell integration installer..."
  INSTALL_CLI_ARGS=(install)
  [[ -n "$REQUESTED_SHELL" ]] && INSTALL_CLI_ARGS+=(--shell "$REQUESTED_SHELL")
  [[ "$AUTO_YES" -eq 1 ]] && INSTALL_CLI_ARGS+=(--yes)

  if [[ "$AUTO_YES" -eq 0 && ! -t 0 && -r /dev/tty ]]; then
    "$CARON_BIN" "${INSTALL_CLI_ARGS[@]}" < /dev/tty
  else
    "$CARON_BIN" "${INSTALL_CLI_ARGS[@]}"
  fi
fi

echo ""
echo "================================================================="
echo "Caron installed at: $APP_DEST"
echo "================================================================="
echo "Next steps:"
echo "  1. Open Caron: open \"$APP_DEST\""
echo "  2. Grant Accessibility permission in:"
echo "       System Settings -> Privacy & Security -> Accessibility"
if [[ "$IS_NOTARIZED" -eq 0 ]]; then
  echo "  3. First launch notice (unnotarized release):"
  echo "       If macOS Gatekeeper warns that Caron cannot be verified,"
  echo "       Right-click $APP_DEST -> Open, or allow it in"
  echo "       System Settings -> Privacy & Security -> Open Anyway."
fi
echo ""
echo "To uninstall everything later:"
echo "  curl -fsSL https://raw.githubusercontent.com/${REPO}/main/install.sh | bash -s -- --uninstall"
echo "================================================================="
