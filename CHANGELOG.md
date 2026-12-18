# Changelog

All notable changes to **Caron** are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [1.0.1] — Released

### Fixed
- **VS Code integrated terminal: suggestions missing on the first keystrokes.** After reopening VS Code (relaunch or restoring a minimized window) or clicking back into the terminal from the editor, typing `cd ` showed nothing until the line was retyped. Caron now turns VS Code's accessibility on as soon as VS Code becomes the active app (instead of on the first keystroke), checks the real `AXManualAccessibility` value before each lookup (VS Code ignores the request while still launching), keeps it on while VS Code is frontmost (released when you switch to another app), and keeps retrying the popup until VS Code's accessibility tree is ready (up to 3 s).

---

## [1.0.0] — Released

### Added
- **End-to-End Signed Auto-Updates (Sparkle 2.11, EdDSA):**
  - `Scripts/sparkle-setup-keys.sh`: guided one-time helper that generates the Ed25519 key pair via Sparkle's `generate_keys` (storing the private key only in the macOS login Keychain), writes the public key to versioned `packaging/sparkle/public-ed-key.txt`, refuses to overwrite an existing key without confirmation, and prints private-key backup instructions.
  - `Scripts/bundle-app.sh` automatically reads `packaging/sparkle/public-ed-key.txt` (with `CARON_SPARKLE_PUBLIC_KEY` override) and validates the 32-byte Ed25519 public key before embedding `SUPublicEDKey` in `Info.plist`.
  - **Fail-closed release packaging (`Scripts/release.sh`):** refuses to ship a release build if no public key is present or if signing with Sparkle's `generate_appcast` fails (requiring explicit `--allow-unsigned-updates` for local test builds). Generates a complete `dist/appcast.xml` ready to attach alongside `Caron-1.0.0.zip` and `.sha256` on GitHub Releases.
  - **Explicit user consent (OFF by default):** Added a two-button choice (*Check Automatically* vs. *Keep Off (Manual Only)*, **neither pre-selected**) to Step 5 of the Setup Assistant explaining that only the release list is fetched from GitHub with zero Mac data. Existing `0.x` users who already completed setup see a simple one-time alert on first launch of `1.0.0`. **Check for Updates…** in the menu bar always works on demand.
  - **Offline end-to-end Sparkle test (`Scripts/test-sparkle-update.sh` & [docs/update-testing.md](docs/update-testing.md)):** Verifies real `0.9.9 → 1.0.0` in-place updates over `127.0.0.1` using ephemeral keys outside the repo and Keychain, and confirms Sparkle rejects both tampered archives and archives signed with a different key.
- **`caron doctor` Updates Diagnostics:**
  - Added an **Updates** section (`configured`, automatic checks on/off, feed URL, and last check time from `SULastCheckTime`) to `caron doctor`, `caron doctor --json`, and **Copy Diagnostics**, without ever exposing the public key or unrelated URLs.
- **Seamless `0.x → 1.0.0` Upgrades:**
  - Preserves all user preferences, custom themes, and shell configurations when installing `1.0.0` over `0.4.0`/`0.5.0`; registered `0.5.0` managed shell script hashes so unmodified `init.{zsh,bash,fish}` files auto-update cleanly to `1.0.0` on launch.

### Fixed
- **VS Code fast-typing reliability (`bc4eb13`):** Improved terminal focus warm-up so rapid keystrokes in VS Code's integrated terminal do not miss early suggestions.
- **Preferences → Themes preview layout (`74a62ae`):** Prevented the live overlay preview in the Themes tab from clipping at narrower window widths.
- **Swift 6.1 CI & test isolation (`f986ef7`, `9599978`, `f1a5d17`, `158b959`):** Renamed `@main` entrypoints (`CaronCLI.swift`, `CaronAppMain.swift`, `CaronBench.swift`), serialized PTY test suites, fixed file descriptor reuse across tests, and tuned frozen-daemon timeout thresholds for slower CI runners.
- **Cleaner documentation (`a56a251`):** Streamlined `README.md` and `README.pt-BR.md` for end users and moved architecture, build, and CLI reference material into [docs/TECHNICAL.md](docs/TECHNICAL.md) and [docs/TECHNICAL.pt-BR.md](docs/TECHNICAL.pt-BR.md).

---

## [0.5.0] — Released

### Added
- **5-Step First-Run Setup Assistant (`SetupAssistantView`):**
  - Replaces the minimal onboarding screen and can be reopened anytime from the menu bar (**Setup Assistant…**) or **Preferences → General**.
  - **Step 1 (Accessibility):** Explains why Accessibility is needed, opens System Settings, auto-detects when trust is granted, and detects stale macOS Accessibility entries caused by replacing `Caron.app` with a differently signed build (showing exact `−` remove / `+` re-add instructions).
  - **Step 2 (Shells):** Detects installed Zsh, Bash, and Fish versions, previews the exact config file and managed snippet for each selected shell, and installs only checked shells with timestamped backups using the same safe logic as `caron install`.
  - **Step 3 (Terminals):** Confirms Terminal.app and iTerm2, detects Visual Studio Code if installed, offers enabling it, and displays the `terminal.integrated.suggest.enabled` notice with one-click copy (**never modifies VS Code's `settings.json`**).
  - **Step 4 (Live Test):** Prompts the user to open a new terminal and type `git `, automatically confirming when Caron delivers its first live suggestion popup (without logging or storing command buffers).
  - **Step 5 (Launch at Login):** Offers optional startup at login and a quick keyboard summary.
- **Optional Launch at Login (`SMAppService.mainApp`):**
  - **Off by default**, available in Step 5 of the Setup Assistant and **Preferences → General**.
  - Always reflects real macOS Login Items state (including external changes in System Settings → General → Login Items) and handles `.requiresApproval` cleanly with an **Open Login Items…** button.
- **Automatic Safe Updates for Managed Shell Scripts:**
  - On launch, Caron compares `~/.config/caron/init.{zsh,bash,fish}` against the bundled version (`# caron-script-version: 0.5.0`) and updates **only Caron-managed `init.*` files** (never touching `~/.zshrc`, `~/.bashrc`, or `config.fish`). Existing auto-reload refreshes open terminal tabs automatically.
  - Protects manual user edits via SHA-256 hashes stored in `~/.config/caron/managed-scripts.json` (plus known legacy hashes for clean `0.1.0`–`0.4.0` upgrades); if local edits are detected, Caron never overwrites them silently and prompts the user to keep or back up & update.
- **`caron doctor` Diagnostics & "Copy Diagnostics":**
  - New `caron doctor` command (human-readable `✓`/`✗`/`!` output with `Fix:` hints on every issue, plus `--json`) checking app/CLI versions, app path, code signature (`Developer ID`, `Apple Development`, `Ad-hoc`, `Invalid`), live Accessibility & socket ping, helper symlink `~/.config/caron/bin/caron`, shells (script installed, version, config block, loaded in current shell), active terminal (`TERM_PROGRAM`, Preferences state, and safe DSR probe when applicable), and VS Code settings conflict.
  - Privacy-scrubbed: replaces home paths and `/Users/<name>` with `~`, never prints certificate emails or command buffers.
  - Added **Copy Diagnostics** button in **Preferences → General**.
- **Open-Source Contribution Infrastructure:**
  - Added macOS GitHub Actions CI (`.github/workflows/ci.yml`: script linting, `swift build`, `swift test`, and `caron-bench --check` with zero secrets/signing).
  - Added [CONTRIBUTING.md](CONTRIBUTING.md), GitHub Issue forms (`bug_report.yml`, `terminal_or_shell_request.yml`, `feature_request.yml`), and Pull Request template.

### Fixed
- **VS Code (`f7167df`, `69c3da7`):** Never disable `AXManualAccessibility` if another assistive tool already enabled it; briefly retry cursor lookup on the first keystroke when returning from the code editor to the terminal.
- **Isolated `$HOME` / `CARON_HOME` handling:** `ShellIntegrationManager`, `CaronCLI` (`install`/`uninstall`/`doctor`), `VSCodeConfigInspector`, and `PreferencesStore` now respect `CARON_HOME` and `$HOME` overrides instead of bypassing them via `homeDirectoryForCurrentUser`. Verified with a full end-to-end `install.sh` test in a fake home.
- **Instant shell auto-reconnect after Caron restarts:** Reset reconnect backoff on `promptReady` in `init.zsh`, `init.bash`, and `caron bridge` (fixing a 2-second reconnect delay in Bash when reopening Caron), verified in real PTY tests across Zsh, Bash 5, and Fish 4.x (including stop/restart and frozen-daemon resilience).

---

## [0.4.0] — Released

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
