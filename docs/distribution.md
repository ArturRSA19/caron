# Caron Release, Signing, Notarization & Sparkle Guide

This document explains how to build signed releases of Caron, configure optional Apple Developer ID notarization, manage Sparkle EdDSA signing keys safely, and publish the Homebrew tap.

> **Security Rule:** Private keys, Apple IDs, app-specific passwords, and Sparkle EdDSA private keys are **NEVER** committed to this repository. All release scripts read secrets exclusively from the macOS Keychain or ephemeral environment variables.

---

## 1. Quick Release Build (Fail-Closed Sparkle Signing)

Once you have generated your Sparkle EdDSA key pair once with `Scripts/sparkle-setup-keys.sh` (see Section 3 below):

```bash
# Build Universal Binary (Apple Silicon + Intel) + SHA-256 + EdDSA-signed appcast.xml into ./dist/
Scripts/release.sh --version 1.0.0 --universal

# Build native architecture only
Scripts/release.sh --version 1.0.0
```

> **Fail-closed safety:** `Scripts/release.sh` **refuses to succeed** if `packaging/sparkle/public-ed-key.txt` (or `CARON_SPARKLE_PUBLIC_KEY`) is missing, or if Sparkle's `generate_appcast` cannot sign the archive with the matching private key in your macOS Keychain. This guarantees a `1.0+` release can never ship accidentally without working signed auto-updates. For non-production local test builds only, pass `--allow-unsigned-updates` (and `--allow-adhoc` if needed).

`Scripts/release.sh` automatically selects a signing certificate in this order:
1. `CARON_SIGN_IDENTITY` (if explicitly set in the environment)
2. First `"Developer ID Application: ..."` certificate in your Keychain (recommended for public distribution)
3. First `"Apple Development: ..."` certificate in your Keychain (local testing / unnotarized builds)
4. Ad-hoc (`-`) **only** if `--allow-adhoc` is explicitly passed.

Outputs in `dist/` (gitignored):
- `dist/Caron-<version>.zip`
- `dist/Caron-<version>.zip.sha256`
- `dist/appcast.xml` *(generated & signed via Sparkle's `generate_appcast`, ready to attach to the GitHub Release)*

Attach **all three files** (`Caron-<version>.zip`, `Caron-<version>.zip.sha256`, and `appcast.xml`) to the GitHub Release `v<version>`.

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
Scripts/release.sh --version 1.0.0 --universal
```

The script automatically:
1. Reads `packaging/sparkle/public-ed-key.txt` (or `CARON_SPARKLE_PUBLIC_KEY`), validates the 32-byte Ed25519 public key, and embeds `SUPublicEDKey` in `Info.plist`.
2. Embeds `Sparkle.framework` into `Caron.app/Contents/Frameworks/` and fixes `@executable_path/../Frameworks` rpath.
3. Signs Sparkle's nested binaries (`Installer.xpc`, `Downloader.xpc`, `Autoupdate`, `Updater.app`, `Sparkle.framework`), `caron` CLI, and `Caron.app` inside-out with hardened runtime (`--options runtime --timestamp`).
4. Submits `Caron-<version>.zip` to `xcrun notarytool submit --wait`.
5. Staples the ticket (`xcrun stapler staple Caron.app`) and re-zips `dist/Caron-<version>.zip`.
6. Computes `dist/Caron-<version>.zip.sha256` and runs Sparkle's `generate_appcast` over a local releases staging directory to emit the signed `dist/appcast.xml`.

### Distributing Without a Developer ID Certificate & Certificate Renewal

If you do not yet have a Developer ID Application certificate, `Scripts/release.sh` still builds and packages `dist/Caron-<version>.zip`, `.sha256`, and signed `dist/appcast.xml` using your `"Apple Development"` certificate.

Users opening an unnotarized build for the first time will need to:
1. Verify the checksum: `shasum -a 256 -c Caron-<version>.zip.sha256`
2. **Right-click** `/Applications/Caron.app` → **Open** → **Open** (or allow it in **System Settings → Privacy & Security → Open Anyway**).

**Accessibility permission across updates & 1-year certificate renewal:**
- When a Sparkle update is signed with the **same** signing identity (`Team ID` / Designated Requirement), macOS preserves Accessibility permission seamlessly when Sparkle replaces `Caron.app` in place and relaunches it.
- An `"Apple Development"` certificate expires after **1 year**. If you renew with the **same Apple Team ID and certificate type**, macOS's Designated Requirement usually keeps Accessibility intact; if you switch Team IDs or migrate from `"Apple Development"` to `"Developer ID Application"`, macOS treats the app as a new code identity and Caron's built-in stale-permission detector guides the user to remove (`−`) and re-add (`+`) Caron in Accessibility once. See [docs/update-testing.md](update-testing.md) for full details.

---

## 3. Sparkle EdDSA Keys (Auto-Updates)

Caron uses Sparkle 2's **EdDSA (Ed25519)** signatures so the app cryptographically verifies every update archive before installing it.

### Generating & Storing Your Key Pair (One-Time)

Run the guided setup helper once on your maintainer Mac (with unlocked login Keychain):

```bash
Scripts/sparkle-setup-keys.sh
```

What it does:
1. Checks whether `packaging/sparkle/public-ed-key.txt` or a Keychain key already exists and refuses to overwrite without explicit confirmation.
2. Invokes Sparkle's official `generate_keys` (stored in `.build/artifacts/sparkle/Sparkle/bin/`) which creates the Ed25519 pair and stores the **private key only in your macOS login Keychain** (service `https://sparkle-project.org`, account `ed25519`).
3. Validates the 32-byte public key and writes **only the public key** to `packaging/sparkle/public-ed-key.txt` (safe to commit so every local build and release embeds `SUPublicEDKey` automatically).
4. Prints the exact private-key backup commands:
   ```bash
   .build/artifacts/sparkle/Sparkle/bin/generate_keys -x /tmp/caron-sparkle-private-key.txt
   # Store the contents in your encrypted password manager (1Password / Bitwarden / Apple Passwords), then remove the temp file:
   rm -P /tmp/caron-sparkle-private-key.txt
   ```
- **NEVER commit the private key** to git or paste it into CI logs. If you ever lose the private key, existing installs cannot verify future updates until users reinstall manually.

### How `appcast.xml` Is Generated

`Scripts/release.sh` automatically stages `dist/Caron-<version>.zip` into a temporary directory and runs Sparkle's official `generate_appcast` with:
- `--download-url-prefix https://github.com/ArturRSA19/caron/releases/download/v<version>/`
- `--full-release-notes-url https://github.com/ArturRSA19/caron/releases/tag/v<version>`
- `--link https://github.com/ArturRSA19/caron`

This produces `dist/appcast.xml` containing the EdDSA signature (`sparkle:edSignature`), exact byte length, `sparkle:minimumSystemVersion` (`14.0`), `sparkle:version` (`CFBundleVersion`), and GitHub Release notes link.

Because Caron's embedded `SUFeedURL` is:
```
https://github.com/ArturRSA19/caron/releases/latest/download/appcast.xml
```
attaching `appcast.xml` alongside `Caron-<version>.zip` and `Caron-<version>.zip.sha256` on each GitHub Release requires **zero extra web hosting**.

### End-to-End Local Update Verification (Offline)

Before publishing, you can verify Sparkle's real download, signature validation, tampering rejection, and in-place replacement offline over `127.0.0.1` using temporary keys:

```bash
Scripts/test-sparkle-update.sh --automated
```

See [docs/update-testing.md](update-testing.md) for both automated and interactive GUI test workflows.

---

## 4. Publishing the Homebrew Tap (`homebrew-caron`)

See [`packaging/homebrew/README.md`](../packaging/homebrew/README.md) for the exact step-by-step guide to create `https://github.com/ArturRSA19/homebrew-caron`, update `sha256` in `Casks/caron.rb`, and audit with `brew audit --cask --strict`.
