# Caron Release, Signing, Notarization & Sparkle Guide

This document explains how to build signed releases of Caron, configure optional Apple Developer ID notarization, manage Sparkle EdDSA signing keys safely, and publish the Homebrew tap.

> **Security Rule:** Private keys, Apple IDs, app-specific passwords, and Sparkle EdDSA private keys are **NEVER** committed to this repository. All release scripts read secrets exclusively from the macOS Keychain or ephemeral environment variables.

---

## 1. Quick Release Build (With or Without Developer ID)

```bash
# Build native release zip + SHA-256 into ./dist/
Scripts/release.sh --version 0.4.0

# Build Universal Binary (Apple Silicon + Intel)
Scripts/release.sh --version 0.4.0 --universal
```

`Scripts/release.sh` automatically selects a signing certificate in this order:
1. `CARON_SIGN_IDENTITY` (if explicitly set in the environment)
2. First `"Developer ID Application: ..."` certificate in your Keychain (recommended for public distribution)
3. First `"Apple Development: ..."` certificate in your Keychain (local testing / unnotarized builds)
4. Ad-hoc (`-`) **only** if `--allow-adhoc` is explicitly passed.

Outputs in `dist/` (gitignored):
- `dist/Caron-<version>.zip`
- `dist/Caron-<version>.zip.sha256`
- `dist/appcast.xml` (if `CARON_SPARKLE_SIGN=1`) or `dist/appcast.xml.template`

---

## 2. Apple Developer ID Signing & Notarization

An `"Apple Development"` certificate works for your own Mac, but macOS Gatekeeper blocks it on other users' Macs. For frictionless public distribution, use a **"Developer ID Application"** certificate from an Apple Developer Program membership:

### One-Time Keychain Setup

1. Create and download a **Developer ID Application** certificate in [developer.apple.com](https://developer.apple.com/account/resources/certificates/list) (or Xcode → Settings → Accounts → Manage Certificates → **+** → **Developer ID Application**).
2. Confirm it is installed:
   ```bash
   security find-identity -v -p codesigning | grep "Developer ID Application"
   ```
3. Store notarization credentials in your macOS Keychain (never in shell history files or git):
   ```bash
   xcrun notarytool store-credentials "caron-notary" \
     --apple-id "you@example.com" \
     --team-id "YOURTEAMID" \
     --password "xxxx-xxxx-xxxx-xxxx"
   ```
   *(Generate the app-specific password at [appleid.apple.com](https://appleid.apple.com).)*

### Building a Signed & Notarized Release

```bash
CARON_NOTARY_PROFILE="caron-notary" \
CARON_SPARKLE_PUBLIC_KEY="<your-base64-ed25519-public-key>" \
CARON_SPARKLE_SIGN=1 \
Scripts/release.sh --version 0.4.0 --universal
```

The script automatically:
1. Embeds `Sparkle.framework` into `Caron.app/Contents/Frameworks/` and fixes `@executable_path/../Frameworks` rpath.
2. Signs Sparkle's nested binaries (`Installer.xpc`, `Downloader.xpc`, `Autoupdate`, `Updater.app`, `Sparkle.framework`), `caron` CLI, and `Caron.app` inside-out with hardened runtime (`--options runtime --timestamp`).
3. Submits `Caron-<version>.zip` to `xcrun notarytool submit --wait`.
4. Staples the ticket (`xcrun stapler staple Caron.app`) and re-zips `dist/Caron-<version>.zip`.
5. Computes `dist/Caron-<version>.zip.sha256` and signs `dist/appcast.xml` with EdDSA.

### Distributing Without a Developer ID Certificate

If you do not yet have a Developer ID Application certificate, `Scripts/release.sh` still builds and packages `dist/Caron-<version>.zip` + `.sha256` using your `"Apple Development"` certificate.

Users opening an unnotarized build for the first time will need to:
1. Verify the checksum: `shasum -a 256 -c Caron-<version>.zip.sha256`
2. **Right-click** `/Applications/Caron.app` → **Open** → **Open** (or allow it in **System Settings → Privacy & Security → Open Anyway**).

---

## 3. Sparkle EdDSA Keys (Auto-Updates)

Caron uses Sparkle 2's **EdDSA (Ed25519)** signatures so the app cryptographically verifies every update archive before installing it.

### Generating & Storing Your Key Pair (One-Time)

Sparkle's official tools are already downloaded by SwiftPM into `.build/artifacts/sparkle/Sparkle/bin/` after running `swift build`:

```bash
# Generates an Ed25519 key pair and stores the PRIVATE key securely in your macOS login Keychain
.build/artifacts/sparkle/Sparkle/bin/generate_keys
```

- **Public key (`SUPublicEDKey`):** Safe to embed in `Info.plist` via `CARON_SPARKLE_PUBLIC_KEY="..."` when running `Scripts/release.sh` (or `Scripts/bundle-app.sh`). Retrieve it anytime with:
  ```bash
  .build/artifacts/sparkle/Sparkle/bin/generate_keys -p
  ```
- **Private key:** Stays in your macOS Keychain under account `ed25519` (service `https://sparkle-project.org`). **Back it up securely** (e.g., encrypted password manager) using:
  ```bash
  .build/artifacts/sparkle/Sparkle/bin/generate_keys -x ~/Desktop/caron-sparkle-private-key.txt
  # Move ~/Desktop/caron-sparkle-private-key.txt into your password manager, then shred/delete the file!
  ```
- **NEVER commit the private key** to git or paste it into CI logs.

### Signing an Appcast Manually (Alternative to `CARON_SPARKLE_SIGN=1`)

```bash
.build/artifacts/sparkle/Sparkle/bin/sign_update dist/Caron-0.4.0.zip
```

Paste the printed `sparkle:edSignature="..."` into `dist/appcast.xml.template`, rename it to `appcast.xml`, and attach `appcast.xml` alongside `Caron-0.4.0.zip` and `Caron-0.4.0.zip.sha256` on the GitHub Release!

Because Caron's default `SUFeedURL` is:
```
https://github.com/ArturRSA19/caron/releases/latest/download/appcast.xml
```
attaching `appcast.xml` directly to each GitHub Release requires **zero extra web hosting**.

---

## 4. Publishing the Homebrew Tap (`homebrew-caron`)

See [`packaging/homebrew/README.md`](../packaging/homebrew/README.md) for the exact step-by-step guide to create `https://github.com/ArturRSA19/homebrew-caron`, update `sha256` in `Casks/caron.rb`, and audit with `brew audit --cask --strict`.
