# Caron 1.0.1

A bug-fix release for the **VS Code integrated terminal** (experimental).

## Fixed

- **Suggestions now appear on the first keystrokes in VS Code.** After reopening VS Code, restoring it from the Dock, or clicking back into the terminal from the editor, typing something like `cd ` could show nothing until you deleted it and typed again. Caron now prepares VS Code as soon as it becomes the active app, so the menu shows up right away.

## How to update

- **Already on 1.0.0?** Use **Check for Updates…** in Caron's menu bar icon, or wait for the automatic check if you turned it on.
- **On 0.4 or 0.5, or new to Caron?** Install with one command:

```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash
```

Or download **`Caron-1.0.1.zip`** below, unzip it and drag **Caron.app** to **Applications**. On first launch, go to **System Settings → Privacy & Security → Open Anyway** (once).

Full changelog: [CHANGELOG.md](https://github.com/ArturRSA19/caron/blob/main/CHANGELOG.md)
