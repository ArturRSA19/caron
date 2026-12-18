# Changelog

All notable changes to **Caron** are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [0.4.0] — Unreleased (Draft)

### Added
- **VS Code Integrated Terminal Diagnostics & Improvements (`Experimental`):**
  - Live `.xterm-helper-textarea` caret positioning directly from `@xterm/xterm`'s `_syncTextArea()` cell bounds inside `.xterm-screen`, supporting bottom/side/editor-tab panels, splits, zoom (`⌘+`/`⌘−`), custom `terminal.integrated.fontSize`, and scroll, with a 0-inset `.xterm-screen` + DSR fallback and raised cell clamps (`40×80` pt).
  - Strict focus rejection for Monaco code editor, Terminal Find bar (`⌘F`), Command Palette (`⌘⇧P`), sidebar, and search inputs.
  - Dynamic `AXManualAccessibility` lifecycle: activates Electron's accessibility bridge only while VS Code's integrated terminal has focus and automatically releases it (`false`) when switching to the code editor or another app (respecting macOS VoiceOver).
  - Read-only `VSCodeConfigInspector` (JSONC parser) that detects the VS Code 1.151+ default `terminal.integrated.suggest.enabled: true` double-popup conflict and surfaces an inline warning + one-click **"Copy Recommended VS Code Settings"** button in **Preferences → Terminals**.
  - Comprehensive diagnosis and 11-scenario manual test plan in [docs/vscode-support.md](docs/vscode-support.md).
- **Opt-In Sparkle Auto-Updates (`Sparkle` 2.11.0, EdDSA):**
  - Integrated `Sparkle.framework` into `Caron.app` (without linking it into the `caron` CLI helper) with EdDSA (`SUPublicEDKey`) signature verification.
  - Strictly **opt-in and OFF by default** (`SUEnableAutomaticChecks = false`, `CaronPreferences.automaticallyChecksForUpdates = false`).
  - Unconditionally disables system profile & custom parameters (`sendsSystemProfile = false`, `allowedSystemProfileKeys = []`, `feedParameters = []`) — the single optional network request in Caron fetches only the signed `appcast.xml`.
  - Added **"Updates (Optional)"** controls in **Preferences → General** and **"Check for Updates…"** in the menu bar.
- **Distribution Pipeline & Installer:**
  - `Scripts/release.sh`: reproducible Release builder with automatic `"Developer ID Application"` signing + optional `xcrun notarytool` notarization & stapling (gracefully falling back to `"Apple Development"` with Gatekeeper notice), `Caron-<version>.zip`, `.sha256` checksum, and optional Sparkle EdDSA appcast generation.
  - `install.sh`: downloads a verified GitHub Release, validates SHA-256 strictly before extraction, installs `/Applications/Caron.app`, invokes `caron install` (preserving preview & confirmation), and provides `install.sh --uninstall` for complete cleanup (app, shell blocks with backups, `~/.config/caron`, preferences, caches).
  - `packaging/homebrew/Casks/caron.rb` & `packaging/homebrew/README.md`: ready-to-publish Homebrew Cask tap template (`ArturRSA19/homebrew-caron`).
  - Maintainer signing, notarization, and Sparkle key guide in [docs/distribution.md](docs/distribution.md).

### Fixed
- **Bash (`init.bash`):** Respect explicit `set enable-bracketed-paste off` in `~/.inputrc` / `$INPUTRC` (and Readline 8.1+ user overrides) instead of unconditionally forcing `bind 'set enable-bracketed-paste on'`. Verified with real Bash 5 PTY tests.
- **Helper CLI discovery (`70254d5`):** `CaronApp` links the `caron` CLI helper into `~/.config/caron/bin/caron` on launch so Bash/Fish hooks find it reliably even when `Caron.app` runs outside `/Applications`.

---

## [0.3.0] — Phase 3

### Added
- **Multi-Shell Support (Bash ≥ 4.3 & Fish 3.6+ / 4.x):**
  - `init.bash`: persistent FIFO-bridged `caron bridge` transport (0 forks per keystroke, never touches user `coproc`), 2-step Readline macros, non-destructive `bash-preexec` / Starship / array `PROMPT_COMMAND` / chained `trap DEBUG` hooks, `~/.inputrc` preservation, `set -o vi` & `ble.sh` auto-disable, auto-reload, and instant `Esc` via `keyseq-timeout`.
  - `init.fish`: native `self-insert` + `expand-abbr` hooks, timeout-bounded `caron ipc` helper (0 forks offline), Fish 3.6 & 4.x `bind` syntax compatibility, auto-reload preserving user bindings, and instant `Esc` via `fish_escape_delay_ms`.
  - `ShellEscaper` with native POSIX (Zsh/Bash) and Fish quoting/escaping rules.
  - Multi-shell `caron install --shell zsh|bash|fish` and `caron uninstall` with timestamped backups and interactive confirmation.
- **Experimental Terminals (`Preferences → Terminals`):**
  - Opt-in support for **Ghostty** (focused surface frame + typeahead-safe DSR `\e[6n]`, skipping `AXBoundsForRange` to avoid scrollback hangs), **WezTerm** (1×/prompt cached `wezterm cli list --format json` + typing delta + DSR fallback), and **VS Code** integrated terminal.
- **Performance Benchmark & Optimizations (`caron-bench`):**
  - Reproducible 16-check benchmark suite (`swift run -c release caron-bench --check`).
  - Memory-mapped `caron-specs.pack` manifest loading, bounded LRU JavaScriptCore spec cache + `autoreleasepool`, and fast-path generator execution achieving `< 5 ms` p95 on static suggestions and `< 14 ms` p95 cold / `< 2 ms` warm on generators.
- **Real PTY Test Suite (`Phase3ShellPTYTests`):**
  - End-to-end PTY verification across Zsh, Bash 5 (with real Starship + `bash-preexec`), and Fish 4.x, plus DSR typeahead safety and offline tests.

### Fixed
- Preserved user Zsh widgets (`_CARON_ORIG_*`) cleanly across `init.zsh` auto-reloads.

---

## [0.2.0] — Phase 2

### Added
- **Complete `withfig/autocomplete` Spec Pack:** Compiled 1,468 specs (716 top-level commands + aliases and dynamic sub-specs) into an 8.2 MB memory-mapped pack (`caron-specs.pack`) executed locally on Apple `JavaScriptCore`.
- **Full Generator Support:** `script` + `postProcess`/`splitOn`, `async custom`, `generateSpec`, `filepaths`, `keyValue`, and `valueList` generators with strict offline network-command blocking, timeouts, and `mtime`/TTL cache.
- **4 Original JSON Themes & SwiftUI Preferences Window (`⌘,`):**
  - `Caron Mist` (Light), `Caron Slate` (Dark), `Caron Ink` (High Contrast), and `Caron Aurora` (Colorful), with automatic macOS Light/Dark switching.
  - Live color, typography, blur, opacity, width, and corner-radius editor with real interactive `OverlayView` preview, theme duplication/reset, shortcuts tab, terminals tab, and per-command toggles.
- **Smart Ordering & Finder Integration:**
  - Everyday `git` subcommands (`status`, `commit`, `push`, `pull`, `checkout`, `add`...) prioritized when typing `git `.
  - Alphabetical directory-first ordering for empty path prefixes.
  - Retina `NSWorkspace.shared.icon(forFile:)` icons with `mtime`-aware cache and macOS Finder color tags.

### Fixed
- Fixed Zsh first-keystroke menu dispatch and nested folder sorting.
- Fixed instant `Esc` response (~10 ms via `KEYTIMEOUT` adjusted in `precmd` and restored in `preexec`).

---

## [0.1.0] — Phase 1 (MVP)

### Added
- Initial native macOS 14+ menu bar app (`Swift 6`, SwiftUI + AppKit `.floating` non-activating `NSPanel` with `NSVisualEffectView`).
- Zsh ZLE integration (`init.zsh`) over `$TMPDIR` Unix domain socket (`zsh/net/socket`, `zle -F -w`, non-blocking, zero lag when app is closed) with reversible `caron install` / `caron uninstall`.
- `Terminal.app` and `iTerm2` cursor positioning via Accessibility API (`AXBoundsForRange`) + geometric fallback and guided Accessibility onboarding window.
- `JavaScriptCore` execution of real `withfig/autocomplete` specs for `git`, `npm`, `cd`, and `ls`, local filesystem suggestions, shell escaping, and IDE-style `↑`/`↓`/`Tab`/`Enter`/`Esc` keyboard navigation.
- Fixed `"Apple Development"` code signing script (`Scripts/bundle-app.sh`) preserving Accessibility permission across rebuilds.
