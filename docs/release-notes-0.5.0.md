# Caron v0.5.0 (Release Notes Draft)

> Native visual IDE-style autocomplete for macOS terminals — open source (MIT), local-first, zero telemetry.

Caron `0.5.0` focuses on **zero-friction first-run setup** so anyone downloading Caron can go from download to working autocomplete in under a minute — without needing to manually run shell commands — plus self-updating shell hooks, `caron doctor` diagnostics, and full CI/contributor readiness.

---

## What's New

### 1. Guided 5-Step Setup Assistant
Replaces the minimal onboarding dialog and can be reopened anytime from the menu bar (**Setup Assistant…**):
1. **Accessibility:** Explains why Accessibility is used, opens System Settings, detects trust automatically, and recognizes stale Accessibility entries (when replacing `Caron.app` with a differently signed build) with clear `−` remove / `+` re-add steps.
2. **Shells:** Auto-detects Zsh, Bash (≥ 4.3), and Fish (3.6+ / 4.x), previews the exact block to append for each checked shell, creates timestamped backups, and installs only what you select.
3. **Terminals:** Shows Terminal.app and iTerm2 ready to go. If Visual Studio Code is installed, offers enabling it and shows the `terminal.integrated.suggest.enabled` notice with one-click copy (never edits your `settings.json`).
4. **Live Test:** Guides you to open a new terminal and type `git `, confirming automatically as soon as the first suggestion popup appears.
5. **Launch at Login:** Optional startup at login (`SMAppService.mainApp`), off by default.

### 2. Optional Launch at Login
- Available in **Setup Assistant** (Step 5) and **Preferences → General** (**off by default**).
- Always reflects the true macOS state in *System Settings → General → Login Items* and guides you if macOS reports *Requires Approval*.

### 3. Always Up-to-Date Shell Scripts (With Edit Protection)
- When Caron launches, it compares `~/.config/caron/init.{zsh,bash,fish}` against its bundled version (`0.5.0`) and updates **only Caron-managed `init.*` scripts** — never touching your `~/.zshrc`, `~/.bashrc`, or `config.fish`. Open terminals automatically pick up the update on their next prompt.
- If you edited an `init.*` script by hand, SHA-256 hash verification catches it, refuses to overwrite silently, and lets you choose between keeping your file or backing it up and updating.

### 4. `caron doctor` & "Copy Diagnostics"
- Run `caron doctor` (or `caron doctor --json`) — or click **Copy Diagnostics** in **Preferences → General** — to get a privacy-scrubbed health check with `✓`/`✗` indicators and concrete `Fix:` hints.
- Checks app/CLI versions, app path, code signature, live Accessibility trust & socket ping, `~/.config/caron/bin/caron` symlink, shells, active terminal + DSR, and VS Code settings conflicts.
- Replaces your home directory with `~` and never includes command history, buffers, or personal certificate emails.

### 5. Reliability & Open-Source Polish
- **VS Code fixes:** Never turns off `AXManualAccessibility` enabled by another tool, and retries briefly on the first keystroke when returning from the code editor to the terminal.
- **Instant reconnect & freeze resilience:** Verified in real Zsh, Bash 5, and Fish 4.x PTYs that closing, freezing, and restarting Caron never stalls your shell and reconnects automatically.
- **Clean `$HOME` / `CARON_HOME` isolation** in `caron install`/`uninstall`/`doctor`.
- Added macOS GitHub Actions CI, `CONTRIBUTING.md`, issue forms, and PR template.

---

## Installation

### Option 1: Installer Script (SHA-256 Verified)
```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash
```

### Option 2: Direct Download (Universal Binary: Apple Silicon + Intel)
1. Download `Caron-0.5.0.zip` and `Caron-0.5.0.zip.sha256`.
2. Verify checksum:
   ```bash
   shasum -a 256 -c Caron-0.5.0.zip.sha256
   ```
3. Unzip, move `Caron.app` to `/Applications`, and open it — the **Setup Assistant** walks you through everything.

> **First Launch Notice (Unnotarized Releases):** If built without a Developer ID notarization ticket, **Right-click** `/Applications/Caron.app` → **Open** (or allow it in **System Settings → Privacy & Security → Open Anyway**). You only need to do this once per release.

### Complete Uninstall
```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash -s -- --uninstall
```
