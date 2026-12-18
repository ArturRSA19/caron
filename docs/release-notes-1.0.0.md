# Caron 1.0.0

**Visual IDE-style autocomplete for your Mac terminal.** As you type, Caron opens a native menu right below your cursor with commands, flags, folders, git branches, and npm scripts — using real Finder icons and color tags, 100% locally on your Mac, open source (MIT), and with zero tracking.

> **Upgrading from Caron 0.4 or 0.5?** Install `1.0.0` once using the command or download below (all your settings, custom themes, and shell setup are preserved) — from `1.0.0` onward, future updates arrive automatically if you allow them.

---

## How to Install

Requires **macOS 14 (Sonoma) or newer** (Apple Silicon and Intel).

### Option 1: One Command (Recommended)

Paste this in Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash
```

### Option 2: Direct Download

1. Download **`Caron-1.0.0.zip`** from the Assets section below.
2. Unzip it and drag **`Caron.app`** into your **Applications** folder.
3. Open **Caron** from Applications — the **Setup Assistant** will guide you through granting Accessibility permission, connecting your shell (Zsh, Bash, or Fish), and running a quick test.

### First Launch on macOS

Caron is not notarized with a paid Apple Developer ID yet, so macOS will show a warning the first time you open it:

1. Try opening **Caron** from Applications.
2. Open **System Settings → Privacy & Security**, scroll down to the Security section, and click **Open Anyway** next to Caron.

You only need to do this once. After `1.0.0`, updates installed by Caron replace the app in place while keeping your Accessibility permission intact.

---

## What's New Since 0.5.0

- **Automatic updates (your choice):** During setup (or once on first launch if you're upgrading from `0.x`), Caron asks whether you want automatic update checks. Nothing is turned on without your choice, and when enabled, Caron only fetches the signed release list from GitHub — no data about your Mac or commands is ever sent. You can also check manually anytime via **Check for Updates…** in the menu bar.
- **Smoother VS Code terminal typing:** Fixed missed suggestions when typing quickly right after switching into VS Code's integrated terminal.
- **Cleaner Themes preview:** Fixed live overlay preview clipping inside **Preferences → Themes**.
- **Update status in diagnostics:** `caron doctor` and **Preferences → General → Copy Diagnostics** now report whether automatic updates are configured, enabled, and when they last checked.
- **Seamless `0.x → 1.0.0` upgrade:** Installing `1.0.0` over `0.4.0` or `0.5.0` keeps all your Preferences, custom JSON themes, and shell configs intact, and automatically updates Caron's managed shell scripts on launch.

---

## Supported Shells & Terminals

- **Shells:** Zsh (macOS default), Bash ≥ 4.3, and Fish 3.6+ / 4.x.
- **Terminals (Supported):** `Terminal.app` and `iTerm2`.
- **Terminals (Experimental, opt-in in Preferences → Terminals):** VS Code integrated terminal, `Ghostty`, and `WezTerm`.

---

## Complete Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash -s -- --uninstall
```

This removes `Caron.app`, its preferences and caches, and the lines added to your shell configuration (keeping a backup).

---

## Technical Details

- **Release assets:**
  - `Caron-1.0.0.zip` — Universal Binary (`arm64` + `x86_64`), build `100` (`CFBundleVersion = 100`, `CFBundleShortVersionString = 1.0.0`).
  - `Caron-1.0.0.zip.sha256` — SHA-256 checksum (verify with `shasum -a 256 -c Caron-1.0.0.zip.sha256`).
  - `appcast.xml` — Sparkle 2.11 appcast signed with EdDSA (Ed25519), served via `https://github.com/ArturRSA19/caron/releases/latest/download/appcast.xml`.
- **Privacy & security:** Every Sparkle update archive is cryptographically verified against Caron's bundled Ed25519 public key (`SUPublicEDKey`) before installation; tampered or differently signed archives are rejected. `sendsSystemProfile` is unconditionally `false`.
- **Full changelog & technical docs:** See [CHANGELOG.md](https://github.com/ArturRSA19/caron/blob/main/CHANGELOG.md), [docs/TECHNICAL.md](https://github.com/ArturRSA19/caron/blob/main/docs/TECHNICAL.md), and [docs/update-testing.md](https://github.com/ArturRSA19/caron/blob/main/docs/update-testing.md).
