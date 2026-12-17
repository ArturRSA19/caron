# Caron

> Native visual IDE-style autocomplete for macOS terminals. Open source (MIT), 100% local, zero telemetry.

*[Leia em Português](README.pt-BR.md)*

<p align="center">
  <img src="Assets/Demo/caron-demo.gif" alt="Caron suggesting folders, git subcommands, branches and npm scripts in Terminal.app" width="800">
</p>

Caron is a lightweight macOS menu bar application written in Swift 6 that renders a floating, non-activating autocomplete popup directly below your terminal cursor—complete with native Finder folder/file icons, Finder color tags, SF Symbols, expected argument hints, descriptions, and JSON themes.

---

## Features (Phase 1 — MVP)

- **Native macOS UI:** Borderless, non-activating `NSPanel` with `NSVisualEffectView` blur, rounded corners, and automatic macOS Light/Dark theme switching (`Caron Mist`, `Caron Slate`, `Caron Ink`, `Caron Aurora`).
- **Zsh Integration (Zero-Block):** Uses Zsh's native `zsh/net/socket`, `zsh/system`, `zsh/zselect`, and `zle -F` modules over a user-private Unix domain socket (`$TMPDIR/caron.sock`, falling back to `/tmp/caron-<uid>/ipc.sock` if `$TMPDIR` exceeds 104 bytes). If Caron is not running, Zsh works normally with zero errors or delay.
- **IDE-Style Key Handling:**
  - Temporary `caron-menu` keymap activates **only** when the popup is visible.
  - Empty `BUFFER` never opens the menu, keeping `↑`/`↓` shell history navigation untouched.
  - `Tab` accepts the highlighted suggestion.
  - `Enter` accepts **only** if you explicitly navigated with `↑`/`↓` in that popup; otherwise `Enter` closes the menu and executes the line normally.
  - **Caron never executes commands**—it only inserts properly Zsh-escaped text into `BUFFER`.
- **Real `withfig/autocomplete` Specs on JavaScriptCore:** Runs compiled JavaScript specs for `git`, `npm`, `cd`, and `ls` inside Apple `JavaScriptCore` locally, with strict offline network-command blocking, generator timeouts, and `mtime`/TTL caching (`git push origin ` lists local branches in < 100 ms).
- **Safe Zsh Escaping:** Escapes spaces, quotes, `$`, `` ` ``, `(`, `)`, `&`, `;`, `*`, `?`, mid-word `~`, and preserves Unicode cleanly.
- **Finder Icons & Color Tags:** Displays real `NSWorkspace.shared.icon(forFile:)` icons (preserving custom macOS folder colors/icons) and Finder color tags alongside SF Symbols for subcommands, options, branches, remotes, and scripts.
- **Supported Terminals (Phase 1):** `Terminal.app` and `iTerm2` via macOS Accessibility API (`AXUIElement` + `kAXBoundsForRangeParameterizedAttribute`), with a window-frame + cursor row/col + font-size fallback.

---

## Privacy Guarantees

- **100% Local:** Caron makes zero outbound network requests. Spec generators attempting to invoke network commands (`curl`, `wget`, `ssh`, etc.) are blocked inside `GeneratorRunner`.
- **No Command Logging:** Command buffers, working directories, and inserted text are never written to logs by default.
- **User-Private IPC:** The local socket is created in `$TMPDIR` (user-private temporary directory) with `0600` permissions.

---

## Requirements

- macOS 14.0 (Sonoma) or later (Apple Silicon & Intel)
- Swift 6.0+ / Xcode Command Line Tools
- Zsh 5.9+ (default on macOS)

---

## Building & Development Code Signing

### Why a Fixed "Apple Development" Certificate Matters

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
```

---

## Shell Installation & Uninstallation

Install the Zsh hook using the bundled `caron` CLI:

```bash
./build/Caron.app/Contents/MacOS/caron install
```

What `caron install` does:
1. Shows the exact block to be appended to the end of `~/.zshrc`.
2. Asks for your explicit confirmation (`[y/N]`).
3. Creates a timestamped backup (`~/.zshrc.caron-backup.<timestamp>`).
4. Installs `~/.config/caron/init.zsh` and appends the managed block **after** existing completions in `~/.zshrc` so tools like `source <(ng completion script)`, `compinit`, `oh-my-zsh`, `zsh-autosuggestions`, and `fzf` remain fully compatible.

Check status anytime:

```bash
./build/Caron.app/Contents/MacOS/caron status
```

Undo everything cleanly (creates a backup, removes the `~/.zshrc` block, and deletes `~/.config/caron/init.zsh`):

```bash
./build/Caron.app/Contents/MacOS/caron uninstall
```

---

## Permissions Required

- **Accessibility (`System Settings → Privacy & Security → Accessibility`):**
  Used solely to query the screen coordinates of the active text caret in `Terminal.app` and `iTerm2`, and to hide the popup immediately when the terminal window moves, resizes, or loses focus. Caron shows a guided onboarding screen on first launch when permission is not yet granted.

---

## Creating Custom Themes

Themes are plain JSON files. Drop a `.json` file into `~/Library/Application Support/Caron/Themes/` and restart Caron:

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
| `IPC` | NDJSON v1 protocol, `$TMPDIR` socket resolution, POSIX non-blocking server & client |
| `Parser` | Zsh lexer (quotes, escapes, pipes, `$(...)`), command parser, `ZshEscaper` |
| `SpecEngine` | Apple `JavaScriptCore` runtime for `withfig/autocomplete` specs, offline `GeneratorRunner`, `FileSystemSuggester`, `SuggestionRanker` |
| `Themes` | JSON theme schema, 4 built-in themes, macOS Light/Dark auto-sync |
| `Overlay` | Non-activating `NSPanel`, SwiftUI list + Finder icons/tags, `CursorLocator` (AX + fallback), `TerminalFocusMonitor` |
| `ShellIntegration` | Cooperative `init.zsh`, reversible `~/.zshrc` installer/uninstaller |
| `Preferences` | Local preferences persistence and Accessibility onboarding UI |

---

## Contributing

Contributions are welcome! Please:
1. Keep everything 100% local (no network calls or telemetry).
2. Add unit/integration tests for parser, escaping, spec evaluation, and IPC changes (`swift test`).
3. Ensure Swift 6 strict concurrency builds cleanly with zero warnings.
4. Recompile updated specs with `node Scripts/compile-specs.mjs <withfig-src> Sources/SpecEngine/Resources/Specs <spec...>`.

---

## License & Attribution

- Caron is licensed under the **MIT License** — see [LICENSE](LICENSE).
- Completion specs (`git`, `npm`, `cd`, `ls`) are compiled from [`withfig/autocomplete`](https://github.com/withfig/autocomplete) under the **MIT License** (Copyright (c) 2021 Hercules Labs Inc.) — see [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
