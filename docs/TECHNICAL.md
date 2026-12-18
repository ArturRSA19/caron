# Caron — Technical Reference

*[Leia em Português](TECHNICAL.pt-BR.md) · [Back to README](../README.md)*

This document covers how Caron works under the hood: shell and terminal internals, building from source, the `caron` CLI, benchmarks, themes and architecture. If you just want to install and use Caron, the [README](../README.md) is all you need.

---

## Features

- **5-Step First-Run Setup Assistant:** Walks new users through Accessibility permission (including stale-signature detection after rebuilds), shell hook selection & preview with backups (Zsh, Bash, Fish), Terminal/VS Code setup (read-only settings notice), live `git ` verification, optional Launch at Login (`SMAppService`, off by default), and explicit automatic-update consent (two neutral buttons, neither pre-selected) — re-openable anytime from the menu bar (**Setup Assistant…**).
- **Self-Updating Shell Scripts (With Edit Protection):** On launch, Caron keeps `~/.config/caron/init.{zsh,bash,fish}` in sync with the app bundle (never modifying `~/.zshrc`/`~/.bashrc`/`config.fish`) and uses SHA-256 hashing so manually edited scripts are never overwritten without asking.
- **Built-In Diagnostics (`caron doctor`):** Run `caron doctor` (or `caron doctor --json`, or click **Copy Diagnostics** in **Preferences → General**) for a privacy-scrubbed health check with `✓`/`✗` indicators and fix hints — including app/CLI versions, signature, Accessibility, socket ping, shells, active terminal, VS Code conflict detection, and Sparkle Updates status (never exposing the public key or unrelated URLs).
- **Native macOS UI:** Borderless, non-activating `.floating` `NSPanel` with `NSVisualEffectView` blur, rounded corners, and automatic macOS Light/Dark theme switching across 4 original JSON themes (`Caron Mist`, `Caron Slate`, `Caron Ink`, `Caron Aurora`).
- **SwiftUI Preferences Window (`⌘,`):** Live theme color, font, radius, width, opacity, and blur editor paired with an interactive live preview of the real overlay; custom JSON theme duplication/reset; shortcuts & `CARON_KEYTIMEOUT` settings; per-terminal toggles; and per-command enable/disable across all 716 specs.
- **Multi-Shell Integration (Zsh, Bash ≥ 4.3, Fish 3.6+ / 4.x):**
  - **Zsh:** Native `zsh/net/socket`, `zsh/system`, `zsh/zselect`, and `zle -F -w` modules (zero forks per keystroke), `precmd` auto-reload preserving user widgets, and instant `Esc` via `KEYTIMEOUT`.
  - **Bash (≥ 4.3 / 5.x via Homebrew):** Persistent FIFO-bridged `caron bridge` transport (zero `fork` per keystroke and never touches Bash's `coproc` slot), 2-step Readline macros, non-destructive `bash-preexec` / Starship / array `PROMPT_COMMAND` / chained `trap DEBUG` hooks, `~/.inputrc` & bracketed-paste preservation, auto-reload, and instant `Esc` via `keyseq-timeout`.
  - **Fish (3.6+ and 4.x):** Native `self-insert` + `expand-abbr` hooks, timeout-bounded `caron ipc` helper (zero spawn when offline), Fish-specific escaping rules, auto-reload preserving user bindings, and instant `Esc` via `fish_escape_delay_ms`.
- **IDE-Style Key Handling (Identical Across Zsh, Bash, and Fish):**
  - Empty `BUFFER` never opens the menu, keeping `↑`/`↓` shell history navigation untouched.
  - `Tab` completes the highlighted (or top) suggestion without running the line.
  - `Enter` uses the highlighted item and lets the shell run the line (`acceptLine`); the top row is pre-selected only when it completes a partially typed word (`cd doc` → `cd Documents/`). With no row highlighted (e.g. `cd ` or `cd Documents/`), `Enter` runs the line exactly as typed.
  - `Esc` closes the menu immediately (~10 ms).
- **Full `withfig/autocomplete` Spec Library on JavaScriptCore:** Bundles 1,468 compiled specs (716 top-level commands + aliases and dynamic `loadSpec`/`createVersionedSpec` sub-specs for `git`, `npm`, `docker`, `kubectl`, `brew`, `cargo`, `aws`, `az`, `gcloud`, `dotnet`, `make`, `cd`, `ls`, etc.) in an 8.2 MB memory-mapped archive (`caron-specs.pack`) with bounded LRU JSC memory caching. Supports `script` + `postProcess`/`splitOn`, `async custom`, `generateSpec`, and `filepaths`/`keyValue`/`valueList` generators with strict offline network-command blocking, timeouts, and `mtime`/TTL caching.
- **Smart Ranking & Ordering:** Everyday `git` subcommands (`status`, `commit`, `push`, `pull`, `checkout`, `add`, ...) surface at the top for `git `; folders and files sort alphabetically (folders first) when nothing is typed yet; command names match by prefix only; plus prefix + fuzzy + local frecency ranking.
- **Shell-Aware Escaping (`ShellEscaper`):** Escapes spaces, quotes, `$`, `` ` ``, `(`, `)`, `&`, `;`, `*`, `?`, mid-word `~`, and preserves Unicode cleanly using POSIX rules for Zsh/Bash and native Fish quoting/escaping rules for Fish (`\'`/`\\` in single quotes, literal `` ` ``/`!` in double quotes).
- **Finder Icons & Color Tags:** Displays HiDPI `NSWorkspace.shared.icon(forFile:)` icons (preserving custom macOS folder colors/icons with `mtime`-aware refresh) and Finder color tags alongside SF Symbols for subcommands, options, branches, remotes, and scripts.
- **Supported & Experimental Terminals:** `Terminal.app` and `iTerm2` (supported via exact Accessibility caret bounds), plus opt-in experimental support for `Ghostty`, `WezTerm`, and `Visual Studio Code` integrated terminal (live `.xterm-helper-textarea` tracking, dynamic `AXManualAccessibility`, and built-in VS Code settings conflict detection).
- **Optional Signed Auto-Updates (Sparkle 2.11, EdDSA):** Disabled by default until explicitly chosen in Setup Assistant Step 5 (or a one-time upgrade alert for `0.x` users) or in **Preferences → General → Updates (Optional)**. Verifies every archive against the bundled Ed25519 public key (`packaging/sparkle/public-ed-key.txt` → `SUPublicEDKey`), installs in place while preserving Accessibility permission (when signed with the same certificate), and sends zero telemetry or system profile data. **Check for Updates…** in the menu bar always works on demand. See [docs/distribution.md](distribution.md) and [docs/update-testing.md](update-testing.md).

---

## Privacy Guarantees

- **Local-First, Zero Telemetry:** Everything runs locally on your Mac. Spec generators attempting to invoke network commands (`curl`, `wget`, `ssh`, etc.) are blocked inside `GeneratorRunner`.
- **Single Optional Network Exception (Auto-Updates):** Optional Sparkle update checks are **disabled by default** and controlled transparently in **Preferences → General**. When enabled (or invoked manually via **Check for Updates…**), Caron fetches only the EdDSA-signed `appcast.xml` from GitHub Releases and sends zero system profile, analytics, or command data.
- **No Command Logging:** Command buffers, working directories, and inserted text are never written to logs by default.
- **User-Private IPC:** The local socket is created in `$TMPDIR` (user-private temporary directory) with `0600` permissions.

---

## Compatibility Matrix

### Shells

| Shell | Status | Minimum Version | Transport | Known Limitations |
| :--- | :--- | :--- | :--- | :--- |
| **Zsh** | **Supported** | Zsh 5.9+ (macOS default) | Native `zsocket` + `zle -F -w` (0 forks/key) | Full feature set including mouse click on overlay |
| **Bash** | **Supported** | **Bash ≥ 4.3** (recommended 5.x via `brew install bash`) | Persistent FIFO `caron bridge` (0 forks/key, never uses `coproc`) | macOS `/bin/bash` 3.2 is not supported (exits silently); auto-disables under `set -o vi` and `ble.sh`; multibyte/paste syncs on next ASCII/control key; mouse-click on overlay cannot push into idle Readline |
| **Fish** | **Supported** | **Fish 3.6+ & 4.x** (`brew install fish`) | Timeout-bounded `caron ipc` (~3–4 ms/key; 0 forks when offline) | Mouse-click on overlay cannot push into idle prompt; Fish 4.x verified in PTY, Fish 3.6 binding branch validated via dedicated unit tests |

### Terminals

| Terminal | Bundle ID | Status | Positioning Strategy | Default | Known Limitations |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Terminal.app** | `com.apple.Terminal` | **Supported** | Exact Accessibility `AXBoundsForRange` + geometric fallback (never uses DSR) | Enabled | — |
| **iTerm2** | `com.googlecode.iterm2` | **Supported** | Exact Accessibility `AXBoundsForRange` + geometric fallback (never uses DSR) | Enabled | — |
| **Ghostty** | `com.mitchellh.ghostty` | **Experimental** | Focused surface `AXFocusedUIElement` frame + typeahead-safe DSR (`\e[6n`) | Disabled (toggle in Preferences → Terminals) | Skips `AXBoundsForRange`/`AXVisibleCharacterRange` to avoid Ghostty Issue #9932 scrollback hangs; complex multi-line prompts may slightly offset |
| **WezTerm** | `com.github.wez.wezterm` | **Experimental** | `wezterm cli list --format json` cached once per prompt (≤ 30 ms timeout) + in-memory typing delta + DSR fallback | Disabled (toggle in Preferences → Terminals) | `wezterm cli list` does not expose `(x, y)` pixel offsets of secondary split panes |
| **VS Code (Integrated Terminal)** | `com.microsoft.VSCode` | **Experimental (opt-in)** | Live `.xterm-helper-textarea` caret inside `.xterm-screen` + dynamic `AXManualAccessibility` + 0-inset `.xterm-screen`/DSR fallback | **Disabled by default** | VS Code 1.151+ enables its own terminal suggest popup by default (`"terminal.integrated.suggest.enabled": false` recommended; Preferences detects and offers one-click copy). Dynamic AX releases when leaving the terminal. See [docs/vscode-support.md](vscode-support.md). |

---

## Requirements

- macOS 14.0 (Sonoma) or later (Apple Silicon & Intel)
- Swift 6.0+ / Xcode Command Line Tools
- One of: Zsh 5.9+ (macOS default), Bash ≥ 4.3 (`brew install bash`), or Fish 3.6+ / 4.x (`brew install fish`)

---

## Installation

### Option 1: Homebrew Cask *(not published yet — tap template in [`packaging/homebrew/`](../packaging/homebrew/))*

```bash
brew tap ArturRSA19/caron
brew install --cask caron
caron install --shell zsh   # or: bash | fish
```

To uninstall completely:

```bash
caron uninstall
brew uninstall --cask --zap caron
```

### Option 2: Installer Script (`install.sh`, SHA-256 Verified)

Downloads the GitHub Release archive, strictly verifies its SHA-256 checksum, installs `/Applications/Caron.app`, and runs `caron install` (with config backup, snippet preview, and interactive confirmation):

```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash
```

To uninstall everything (app, `~/.config/caron`, preferences, caches, and shell config blocks with backups):

```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash -s -- --uninstall
```

> **First Launch Notice (Unnotarized Builds):** Releases built without an Apple **Developer ID Application** notarization ticket will trigger a macOS Gatekeeper warning on first open. After verifying the SHA-256 checksum, **Right-click** `/Applications/Caron.app` → **Open** (or allow it in **System Settings → Privacy & Security → Open Anyway**). You only need to do this once per release.

### Option 3: Build & Sign Manually from Source

#### Why a Fixed "Apple Development" Certificate Matters

macOS ties **Accessibility permission** (`Privacy & Security → Accessibility`) to an app's code signature (CDHash / designated requirement). If you sign development builds with ad-hoc signing (`-`), the CDHash changes on every rebuild and macOS silently revokes Accessibility trust until you remove and re-add `Caron.app`.

To keep Accessibility permission intact across rebuilds:

1. **Recommended (Apple Development certificate):**
   - Open Xcode → **Settings → Accounts** → sign in with your Apple ID (free personal Apple IDs work!) → click **Manage Certificates…** → **+** → **Apple Development**.
   - Verify it is visible in your Keychain:
     ```bash
     security find-identity -v -p codesigning
     ```
   - `Scripts/bundle-app.sh` automatically detects your first `"Apple Development: ..."` certificate, or you can pick one explicitly:
     ```bash
     CARON_SIGN_IDENTITY="Apple Development: Your Name (TEAMID)" Scripts/bundle-app.sh
     ```
2. **Alternative (Fixed Local Self-Signed Certificate):**
   - Open **Keychain Access → Certificate Assistant → Create a Certificate…**
   - Name: `Caron Dev Signing`, Identity Type: `Self Signed Root`, Certificate Type: `Code Signing`.
   - Build with:
     ```bash
     CARON_SIGN_IDENTITY="Caron Dev Signing" Scripts/bundle-app.sh
     ```
3. **Temporary Ad-Hoc Build (not recommended for repeated dev runs):**
   ```bash
   Scripts/bundle-app.sh --allow-adhoc
   ```

### Build, Bundle, and Run

```bash
# Run unit & integration tests
swift test

# Build and sign Caron.app (Universal Binary optional with --universal)
Scripts/bundle-app.sh

# Launch menu bar app
open build/Caron.app

# Build a signed release archive + SHA-256 + EdDSA-signed appcast.xml (fails closed if Sparkle key is missing)
Scripts/release.sh --version 1.0.0 --universal

# Local-only test build without Sparkle signing
Scripts/release.sh --version 1.0.0 --allow-unsigned-updates --allow-adhoc
```

For Sparkle EdDSA key setup (`Scripts/sparkle-setup-keys.sh`), Developer ID signing, `notarytool` notarization, and offline update testing (`Scripts/test-sparkle-update.sh`), see [docs/distribution.md](distribution.md), [docs/update-testing.md](update-testing.md), and [CHANGELOG.md](../CHANGELOG.md).

---

## Shell Installation & Uninstallation

Install the hook for your shell using the bundled `caron` CLI:

```bash
# Zsh (~/.zshrc)
./build/Caron.app/Contents/MacOS/caron install --shell zsh

# Bash >= 4.3 (~/.bashrc or ~/.bash_profile)
./build/Caron.app/Contents/MacOS/caron install --shell bash

# Fish 3.6+ / 4.x (~/.config/fish/config.fish)
./build/Caron.app/Contents/MacOS/caron install --shell fish
```

What `caron install` does:
1. Detects your shell version (warning if only macOS `/bin/bash` 3.2 is found) and shows the exact block to append.
2. Asks for your explicit confirmation (`[y/N]`).
3. Creates a timestamped backup of your shell config (`*.caron-backup.<timestamp>`).
4. Installs `~/.config/caron/init.<shell>` and appends the managed block **after** existing tools so `ng completion`, `compinit`, `oh-my-zsh`, `zsh-autosuggestions`, `starship`, `bash-preexec`, `~/.inputrc`, and `fzf` remain compatible.

Check status or run full privacy-scrubbed diagnostics anytime:

```bash
caron doctor          # human-readable ✓/✗ diagnostics with fix hints (home scrubbed to ~)
caron doctor --json   # structured JSON diagnostics
caron status          # quick connection & shell summary
```

Undo cleanly (for one shell or all shells; creates backups, removes managed blocks, and deletes `~/.config/caron/init.*`):

```bash
./build/Caron.app/Contents/MacOS/caron uninstall             # removes all installed shell hooks
./build/Caron.app/Contents/MacOS/caron uninstall --shell bash
```

---

## Performance & Benchmarks

Run the reproducible benchmark suite anytime:

```bash
swift run -c release caron-bench --check
```

Measured on Apple Silicon (macOS, release build, 1,468 specs / 8.2 MB `caron-specs.pack`):
- **Startup (`SpecPackReader` mmap + 4-spec warm-up):** ~22.6 ms total, ~18.2 MB RSS.
- **Static suggestions (target p95 < 50 ms):** `0.03 ms` (`cd` catalog) to `4.87 ms` (`aws `), with `git ` at `0.84 ms` p95.
- **Generator suggestions (target p95 < 100 ms):** `git push origin ` `7.77 ms` cold / `0.23 ms` warm; `npm run ` `11.61 ms` cold / `0.49 ms` warm; `make ` `13.74 ms` cold / `1.03 ms` warm.
- **Multi-spec RSS (after 50 diverse specs + 2,200 completions):** ~52.4 MB RSS (bounded via LRU JSC spec eviction + `autoreleasepool`).

---

## Permissions Required

- **Accessibility (`System Settings → Privacy & Security → Accessibility`):**
  Used solely to query the screen coordinates of the active text caret in `Terminal.app` and `iTerm2`, and to hide the popup immediately when the terminal window moves, resizes, or loses focus. Caron shows a guided onboarding screen on first launch when permission is not yet granted.

---

## Creating Custom Themes

You can customize any theme visually in **Caron → Preferences… → Themes** with live preview, duplicate a built-in theme into a custom JSON file, or drop a `.json` file directly into `~/Library/Application Support/Caron/Themes/`:

```json
{
  "id": "my-theme",
  "name": "My Theme",
  "appearance": "dark",
  "blurMaterial": "hudWindow",
  "colors": {
    "background": "#131926D9",
    "footerBackground": "#0D121DE6",
    "selection": "#38BDF82E",
    "selectionBorder": "#38BDF866",
    "primaryText": "#F8FAFC",
    "secondaryText": "#94A3B8",
    "descriptionText": "#CBD5E1",
    "border": "#334155A6",
    "accent": "#38BDF8",
    "matchHighlight": "#5EEAD4"
  },
  "typography": {
    "fontFamily": "SF Mono",
    "fontSize": 13,
    "secondaryFontSize": 12,
    "descriptionFontSize": 11.5
  },
  "metrics": {
    "cornerRadius": 10,
    "width": 430,
    "rowHeight": 28,
    "maxVisibleItems": 8,
    "opacity": 0.96
  }
}
```

Supported `blurMaterial` values: `"popover"`, `"hudWindow"`, `"menu"`, `"sidebar"`. Colors use `#RRGGBB` or `#RRGGBBAA` hex format.

---

## Architecture

| Module | Responsibility |
| :--- | :--- |
| `IPC` | NDJSON v1 protocol (compact JSON, sync `expectReply`, `ephemeral` sessions), `$TMPDIR` socket resolution, POSIX non-blocking server & client |
| `Parser` | Shell lexer (quotes, escapes, pipes, `$(...)`), command parser, `ShellEscaper` (`zsh`, `bash`, `fish`) |
| `SpecEngine` | Apple `JavaScriptCore` runtime with bounded LRU cache for all `withfig/autocomplete` specs (`caron-specs.pack`), fast `GeneratorRunner`, `FileSystemSuggester`, `SuggestionRanker` |
| `Themes` | JSON theme schema, 4 original built-in themes, user JSON persistence, macOS Light/Dark auto-sync |
| `Overlay` | Non-activating `.floating` `NSPanel`, SwiftUI list + Retina Finder icons/tags, `CursorLocator` (Terminal.app, iTerm2, Ghostty, WezTerm cached CLI, opt-in VS Code), `TerminalFocusMonitor` |
| `ShellIntegration` | Cooperative `init.zsh`, `init.bash` (FIFO bridge + non-destructive hooks), `init.fish` (3.6 & 4.x), reversible multi-shell installer/uninstaller |
| `Preferences` | Local preferences persistence, Accessibility onboarding UI, and SwiftUI Preferences window with live theme preview & experimental terminal toggles |
| `CaronCLI` / `CaronBench` | Multi-shell installer, fast non-GUI helpers (`caron ipc`, `caron bridge`, `caron dsr`), and reproducible performance benchmark (`caron-bench`) |

---

## Contributing

Contributions are welcome! See **[CONTRIBUTING.md](../CONTRIBUTING.md)** for full build, testing, spec-recompilation, and PR guidelines. Key rules:
1. Keep everything local-first (no telemetry or unsolicited network calls).
2. Add unit/PTY tests for parser, escaping, spec evaluation, shell hooks, or diagnostics (`swift test`) and verify `swift run -c release caron-bench --check`.
3. Ensure Swift 6 strict concurrency builds cleanly with zero warnings.
4. Recompile all specs with `node Scripts/compile-specs.mjs <withfig-src> Sources/SpecEngine/Resources/Specs --all`.

---

## License & Attribution

- Caron is licensed under the **MIT License** — see [LICENSE](../LICENSE).
- Completion specs (`Sources/SpecEngine/Resources/Specs/caron-specs.pack`) are compiled from [`withfig/autocomplete`](https://github.com/withfig/autocomplete) under the **MIT License** (Copyright (c) 2021 Hercules Labs Inc.) — see [THIRD_PARTY_LICENSES.md](../THIRD_PARTY_LICENSES.md).
- Optional EdDSA-signed auto-updates use [`sparkle-project/Sparkle`](https://github.com/sparkle-project/Sparkle) under the **MIT License** — see [THIRD_PARTY_LICENSES.md](../THIRD_PARTY_LICENSES.md).
