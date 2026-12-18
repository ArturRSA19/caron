# Contributing to Caron

Thank you for your interest in contributing to **Caron**! Caron is an MIT-licensed, native macOS terminal autocomplete app built in Swift 6 with a strict local-first, zero-telemetry architecture.

---

## Core Design Principles (Please Preserve)

1. **Local-first & zero telemetry:** Never add analytics, crash reporters, or background network calls. The only optional network feature is Sparkle update checking (disabled by default, EdDSA-verified, zero system profile).
2. **Never log command buffers:** Command lines may contain tokens, passwords, or secrets. Diagnostics (`caron doctor`) must scrub home paths (`~`) and never include buffers or history.
3. **Never hang or slow down the shell:** All shell-side IPC must be non-blocking or strictly timeout-bounded. When `Caron.app` is closed or frozen, Zsh, Bash, and Fish must continue working normally and reconnect automatically when Caron returns.
4. **Preserve keyboard rules across Zsh, Bash, and Fish:**
   - Empty buffer never opens the menu (`↑`/`↓` stay native shell history).
   - `Tab` completes the highlighted (or top) item without running the line.
   - `Enter` runs the line as typed unless an item is highlighted (pre-selected only when it completes a partially typed word), in which case it completes and lets the shell run the line (`acceptLine`).
   - `Esc` closes the menu immediately (~10 ms), restoring the user's timeout before command execution.
   - Never break existing user keybindings or shell hooks (`_CARON_ORIG_*`, `starship`, `bash-preexec`, `~/.inputrc`, `ng completion`, `fzf`).
5. **Swift 6 strict concurrency:** All modules build with `swiftLanguageModes: [.v6]` and zero warnings.

---

## Prerequisites

- macOS 14.0 (Sonoma) or newer (Apple Silicon or Intel)
- Xcode 16+ / Swift 6.0+
- For full multi-shell PTY tests:
  ```bash
  brew install bash fish starship bash-preexec
  ```
- Optional (for recompiling completion specs): Node.js 18+

---

## Building, Testing, and Benchmarking

```bash
# Build all targets (CaronApp, caron CLI, caron-bench)
swift build

# Run the entire test suite (unit, IPC, real Zsh/Bash 5/Fish PTYs, install.sh isolation)
swift test

# Run the reproducible performance benchmark (targets: static p95 < 50 ms, generator p95 < 100 ms)
swift run -c release caron-bench --check

# Package and sign Caron.app locally (uses your fixed "Apple Development" certificate)
Scripts/bundle-app.sh
open build/Caron.app
```

> **Tip on Accessibility Permission:** Use a fixed `"Apple Development"` certificate (free personal Apple IDs work in Xcode → Settings → Accounts) so macOS does not revoke Accessibility permission on every rebuild. Pass `--allow-adhoc` only for quick throwaway builds.

---

## Architecture Overview

| Module | Location | Purpose |
| :--- | :--- | :--- |
| `IPC` | `Sources/IPC` | Compact NDJSON v1 protocol, `$TMPDIR` socket resolution, non-blocking Unix socket server & client |
| `Parser` | `Sources/Parser` | Lexer (quotes, escapes, pipes, subshells), command parser, POSIX & Fish `ShellEscaper` |
| `SpecEngine` | `Sources/SpecEngine` | JavaScriptCore runtime for `caron-specs.pack`, offline `GeneratorRunner`, `FileSystemSuggester`, `SuggestionRanker` |
| `Themes` | `Sources/Themes` | JSON theme schema, 4 built-in themes, custom JSON theme persistence |
| `Overlay` | `Sources/Overlay` | Non-activating `.floating` `NSPanel`, SwiftUI list (deduplicated IDs, no `.id(index)`), `CursorLocator`, `TerminalFocusMonitor` |
| `ShellIntegration` | `Sources/ShellIntegration` | `init.zsh`, `init.bash`, `init.fish`, reversible installer/uninstaller, safe SHA-256 script sync, `CodeSignatureInspector`, `VSCodeConfigInspector`, `CaronDoctor` |
| `Preferences` | `Sources/Preferences` | Local preferences store, 5-step Setup Assistant, Launch at Login (`SMAppService`), Preferences window |
| `CaronApp` / `CaronCLI` / `CaronBench` | `Sources/Caron*` | Menu bar app (+ opt-in Sparkle), fast non-GUI CLI (`caron install/uninstall/doctor/ipc/bridge/dsr`), benchmark tool |

---

## Adding or Updating Completion Specs

Caron bundles compiled open-source specs from [`withfig/autocomplete`](https://github.com/withfig/autocomplete) (MIT License) into `Sources/SpecEngine/Resources/Specs/caron-specs.pack`.

To recompile specs from a local checkout of `withfig/autocomplete` (or add a new TypeScript spec in its `src/` folder):

```bash
node Scripts/compile-specs.mjs /path/to/withfig-autocomplete/src Sources/SpecEngine/Resources/Specs --all
```

Then run `swift test` and `swift run -c release caron-bench --check` to verify that:
- Proprietary specs remain excluded.
- The spec loads cleanly in Apple JavaScriptCore.
- No generator invokes blocked network commands.
- Startup time, RSS, and p95 latencies stay within targets.

---

## Submitting a Pull Request

1. Fork the repository and create a descriptive branch (`feat/...` or `fix/...`).
2. Keep commits small, focused, and clearly described.
3. Add unit or PTY tests covering your change.
4. Run `swift test` and `swift run -c release caron-bench --check` locally.
5. Fill out the Pull Request template and include relevant `caron doctor` or benchmark output when applicable.
