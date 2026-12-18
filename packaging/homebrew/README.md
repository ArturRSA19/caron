# Homebrew Tap Template for Caron (`homebrew-caron`)

This directory contains the ready-to-publish Homebrew Cask definition for the future
[`ArturRSA19/homebrew-caron`](https://github.com/ArturRSA19/homebrew-caron) tap repository.
Nothing here has been published yet.

## One-time Tap Setup

1. Create a public GitHub repository named `homebrew-caron` under your account (`ArturRSA19/homebrew-caron`).
2. Copy `Casks/caron.rb` into that repository at `Casks/caron.rb`.
3. Update `version` and `sha256` in `Casks/caron.rb` using the checksum emitted by `Scripts/release.sh`
   (inside `dist/Caron-<version>.zip.sha256`).
4. Push `homebrew-caron` to GitHub after the corresponding GitHub Release (`v1.0.0`) is published.

## Updating on Each Release

```bash
# 1. Build signed release zip, SHA-256 & appcast.xml locally in the caron repo
Scripts/release.sh --version 1.0.0 --universal

# 2. Copy the SHA-256 from dist/Caron-1.0.0.zip.sha256 into Casks/caron.rb
cat dist/Caron-1.0.0.zip.sha256

# 3. Validate the cask formula locally before pushing to homebrew-caron
brew audit --cask --strict Casks/caron.rb
```

## End-User Installation (once the tap is live)

```bash
brew tap ArturRSA19/caron
brew install --cask caron
caron install --shell zsh   # or bash / fish
```

## End-User Uninstallation

```bash
caron uninstall
brew uninstall --cask --zap caron
```
