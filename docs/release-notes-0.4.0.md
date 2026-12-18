# Caron v0.4.0 (Release Notes Draft)

> Native visual IDE-style autocomplete for macOS terminals — open source (MIT), local-first, zero telemetry.

## Highlights

### 1. Improved VS Code Integrated Terminal Support (`Experimental`)
Caron 0.4.0 significantly upgrades positioning, focus detection, and performance for the Visual Studio Code integrated terminal (`com.microsoft.VSCode`):
- **Live caret tracking:** Reads `@xterm/xterm`'s live `.xterm-helper-textarea` cursor cell frame directly inside `.xterm-screen`, keeping the popup anchored below the cursor across bottom/side/editor-tab panels, splits, window zoom (`⌘+`/`⌘−`), custom `terminal.integrated.fontSize`, and scroll, with a zero-inset `.xterm-screen` + DSR fallback.
- **Dynamic `AXManualAccessibility`:** Enables Electron's accessibility bridge only while the integrated terminal has focus and automatically releases it when switching to the code editor or another app (respecting macOS VoiceOver).
- **Conflict detection in Preferences:** Detects VS Code 1.151+'s built-in terminal IntelliSense default (`"terminal.integrated.suggest.enabled": true`) in your `settings.json` and provides a one-click **"Copy Recommended VS Code Settings"** button in **Preferences → Terminals**.
- **Status:** Remains **Experimental (opt-in / off by default)** in `0.4.0` until users disable VS Code's built-in terminal suggest popup and multi-layout / external-monitor positioning is verified visually. See [docs/vscode-support.md](vscode-support.md) for setup and the 11-scenario checklist.

### 2. Optional Sparkle Auto-Updates (EdDSA-Signed)
- Caron now integrates **Sparkle 2.11** for EdDSA-verified updates.
- **Privacy-first opt-in:** Automatic update checks are **OFF by default** and never send telemetry, hardware/OS profiles, or command data — update checks fetch only the signed `appcast.xml` from GitHub Releases.
- Enable or check manually anytime in **Preferences → General → Updates (Optional)** or via **Check for Updates…** in the menu bar.

### 3. Reproducible Release Packaging, `install.sh`, and Homebrew Cask Template
- Added `install.sh` with strict SHA-256 verification and a full `--uninstall` path (removes `Caron.app`, shell hooks with backups, `~/.config/caron`, and preferences).
- Added `Scripts/release.sh` supporting `"Developer ID Application"` signing + `xcrun notarytool` notarization/stapling, SHA-256 generation, and EdDSA appcast signing.
- Added ready-to-publish Homebrew Cask tap templates in `packaging/homebrew/`.

### 4. Fixes
- **Bash (`init.bash`):** Respects explicit `set enable-bracketed-paste off` in `~/.inputrc` / `$INPUTRC` instead of forcing bracketed paste on.
- **Helper CLI discovery:** Automatically links `caron` into `~/.config/caron/bin/caron` so Bash and Fish hooks work even when `Caron.app` is launched outside `/Applications`.

---

## Installation

### Option 1: Installer Script (SHA-256 Verified)
```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash
```

### Option 2: Homebrew Cask *(once the `ArturRSA19/homebrew-caron` tap is live)*
```bash
brew tap ArturRSA19/caron
brew install --cask caron
caron install --shell zsh   # or bash / fish
```

### Option 3: Direct Download & Manual SHA-256 Verification
1. Download `Caron-0.4.0.zip` and `Caron-0.4.0.zip.sha256` from this release.
2. Verify integrity:
   ```bash
   shasum -a 256 -c Caron-0.4.0.zip.sha256
   ```
3. Unzip and drag `Caron.app` to `/Applications`.
4. Install your shell hook:
   ```bash
   /Applications/Caron.app/Contents/MacOS/caron install --shell zsh   # or bash / fish
   ```

---

## First Launch & macOS Gatekeeper Notice

> **Note for unnotarized builds:** If this release was built without an Apple **Developer ID Application** notarization ticket, macOS Gatekeeper will warn on first launch that Apple cannot verify the developer.
>
> To open Caron safely after verifying its SHA-256 checksum:
> 1. **Right-click** `/Applications/Caron.app` in Finder and choose **Open**, then click **Open** in the dialog; **or**
> 2. Open **System Settings → Privacy & Security**, scroll down to Security, and click **Open Anyway** next to Caron.
>
> You only need to do this once per release.

Then grant **Accessibility** permission in **System Settings → Privacy & Security → Accessibility** so Caron can position the popup beneath your cursor.

---

## Complete Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash -s -- --uninstall
```

---

## Compatibility Summary

- **macOS:** 14.0 (Sonoma) or newer (Apple Silicon & Intel)
- **Shells:** Zsh 5.9+, Bash ≥ 4.3 (Homebrew 5.x recommended), Fish 3.6+ & 4.x
- **Terminals:** Terminal.app & iTerm2 (Supported); Ghostty, WezTerm, VS Code Integrated Terminal (Experimental, opt-in)
