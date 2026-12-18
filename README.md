# Caron

[![CI](https://github.com/ArturRSA19/caron/actions/workflows/ci.yml/badge.svg)](https://github.com/ArturRSA19/caron/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/ArturRSA19/caron)](https://github.com/ArturRSA19/caron/releases/latest)

**Autocomplete for your Mac terminal.** As you type, Caron shows a small menu right under your cursor with commands, options, folders, git branches and npm scripts, just like the suggestions in a code editor.

*[Leia em Português](README.pt-BR.md)*

<p align="center">
  <img src="Assets/Demo/caron-demo.gif" alt="Caron suggesting folders, git subcommands, branches and npm scripts in Terminal.app" width="800">
</p>

- **Knows 700+ commands**: `git`, `npm`, `docker`, `brew`, `kubectl`, `aws` and many more.
- **Looks native**: real Finder icons and color tags, light and dark themes.
- **Private**: everything runs on your Mac. No account, no tracking, nothing sent anywhere.
- **Free and open source** (MIT).

---

## Install

You need **macOS 14 (Sonoma) or newer**. Works on Apple Silicon and Intel Macs.

**Option 1: one command.** Paste this into Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash
```

**Option 2: download.** Get `Caron-x.y.z.zip` from the [latest release](https://github.com/ArturRSA19/caron/releases/latest), unzip it and drag **Caron.app** to your **Applications** folder.

Caron can update itself automatically if you allow it during setup (or anytime in **Preferences → General**).

### First launch

1. Open **Caron** from Applications.
2. macOS may say it can't verify the developer (Caron isn't notarized by Apple yet). Go to **System Settings → Privacy & Security**, scroll down and click **Open Anyway**. You only do this once.
3. The **Setup Assistant** opens and walks you through the rest: allowing Accessibility (so Caron can find your cursor), connecting your shell, and a quick test.

That's it. Open a new terminal window and start typing, for example `git ` or `cd `.

---

## How to use

| Key | What it does |
| :--- | :--- |
| `↑` `↓` | Move through the suggestions |
| `Tab` | Complete with the selected suggestion |
| `Enter` | Run the command (with the selected suggestion, if one is highlighted) |
| `Esc` | Close the menu |

Caron lives in your **menu bar**. From there you can turn it on or off, pick a theme, reopen the Setup Assistant and open **Preferences** (`⌘,`) to change colors, fonts, size and which commands show suggestions.

---

## Where it works

- **Terminals:** Terminal.app and iTerm2. Also, in testing (turn them on in **Preferences → Terminals**): VS Code's built-in terminal, Ghostty and WezTerm.
- **Shells:** zsh (the Mac default), bash 4.3 or newer, and fish.

**Using VS Code?** Turn it on in **Preferences → Terminals** and turn off VS Code's own terminal suggestions so you don't get two menus. Caron shows you exactly how.

---

## Something not working?

1. Open **Preferences → General** and click **Copy Diagnostics**. It checks everything (permission, shell setup, terminal) and never includes your commands or personal folders.
2. [Open an issue](https://github.com/ArturRSA19/caron/issues/new/choose) and paste the result.

## Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash -s -- --uninstall
```

This removes the app, its settings and the lines it added to your shell configuration (a backup is kept).

---

## Learn more

- **[Technical reference](docs/TECHNICAL.md)**: how it works, building from source, shell and terminal details, the `caron` command line tool, themes and benchmarks.
- **[Contributing](CONTRIBUTING.md)**: how to build, test and send changes.
- **[Changelog](CHANGELOG.md)**: what changed in each version.

## License

Caron is [MIT licensed](LICENSE). Command suggestions come from the [`withfig/autocomplete`](https://github.com/withfig/autocomplete) specs (MIT). See [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
