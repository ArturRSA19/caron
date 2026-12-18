# Caron — End-to-End Sparkle Auto-Update Testing (`0.9.9` → `1.0.0`)

This guide documents how Caron's Sparkle 2.11.0 auto-update pipeline is verified end-to-end **without external network access**, **without touching macOS Keychain**, and **without committing any test keys to git**.

---

## 1. How the Local Verification Works (`Scripts/test-sparkle-update.sh`)

`Scripts/test-sparkle-update.sh` creates an isolated temporary workspace under `$TMPDIR/caron-sparkle-e2e.*` (deleted automatically on exit) and executes:

1. **Ephemeral Ed25519 keys (outside repo & Keychain):**
   Generates two temporary 32-byte Ed25519 key pairs via Apple `CryptoKit`:
   - **Key A (valid test key):** public key embedded in `SUPublicEDKey` of both `0.9.9` and `1.0.0`.
   - **Key B (wrong key):** independent Ed25519 key pair used to simulate an untrusted signer.
2. **Debug test bundles (`0.9.9` build 99 and `1.0.0` build 100):**
   Bundles both apps in Debug configuration so the `#if DEBUG`-only `CARON_TEST_FEED_URL` loopback override in `UpdateController.swift` is available. (In Release builds, `#if DEBUG` is compiled out completely — Release apps accept only the `https://` `SUFeedURL` from `Info.plist`.)
3. **Genuine Sparkle `generate_appcast` feeds on `127.0.0.1`:**
   Serves three feeds from an ephemeral local HTTP server (`python3 -m http.server --bind 127.0.0.1`):
   - `/appcast.xml` — genuine `Caron-1.0.0.zip` signed with **Key A**.
   - `/tampered/appcast.xml` — `Caron-1.0.0.zip` with **1 byte flipped** in the middle of the archive, keeping Key A's original `sparkle:edSignature`.
   - `/wrong-key/appcast.xml` — genuine `Caron-1.0.0.zip` signed via `generate_appcast --ed-key-file` with **Key B**.
4. **Real `Sparkle.framework` `SPUUpdater` verification:**
   Drives Sparkle 2.11.0's live `SPUUpdater` against `installed/Caron.app` (`0.9.9`, build `99`) across all three feeds in sequence.

---

## 2. Recorded Automated Test Results

Command executed on macOS (`arm64`, Sparkle `2.11.0`):

```bash
Scripts/test-sparkle-update.sh --automated
```

Observed results:

| Case | Feed | Expected | Observed Result | Installed Version After |
| :--- | :--- | :--- | :--- | :--- |
| **1. Tampered zip (1 byte flipped)** | `/tampered/appcast.xml` | Reject update | **PASS** — Sparkle rejected with `SUSparkleErrorDomain` code `4005` (*"The update is improperly signed and could not be validated"*, underlying code `10`: *"Update validation was a failure"*) | `0.9.9` (unchanged) |
| **2. Wrong EdDSA signing key (Key B ≠ Key A)** | `/wrong-key/appcast.xml` | Reject update | **PASS** — Sparkle rejected with `SUSparkleErrorDomain` code `4005` (*"The update is improperly signed and could not be validated"*, underlying code `10`: *"Update validation was a failure"*) | `0.9.9` (unchanged) |
| **3. Valid signed update (Key A)** | `/appcast.xml` | Download, verify EdDSA, install in place | **PASS** — Sparkle downloaded `Caron-1.0.0.zip`, verified EdDSA signature, extracted, and replaced `Caron.app` in place | **`1.0.0` (build `100`)** |

---

## 3. Interactive GUI & Accessibility Persistence Verification

To visually verify the Sparkle macOS dialog, relaunch, Accessibility preservation, and automatic shell-script sync using your real fixed `"Apple Development"` certificate:

```bash
Scripts/test-sparkle-update.sh \
  --interactive \
  --sign-identity "Apple Development: Your Name (TEAMID)"
```

Follow the printed commands in a second terminal:
1. Launch `0.9.9` pointed at `/tampered/appcast.xml` → click **Check for Updates…** → click **Install Update** → confirm Sparkle displays an error refusing the tampered archive and leaves `0.9.9` installed.
2. Launch `0.9.9` pointed at `/wrong-key/appcast.xml` → click **Check for Updates…** → confirm Sparkle refuses the wrong-key archive.
3. Launch `0.9.9` pointed at `/appcast.xml` → grant Accessibility to that test bundle (if not already trusted) → click **Check for Updates…** → click **Install and Relaunch**:
   - Confirm Sparkle replaces `Caron.app` in the **same folder** (whether `/Applications` or a custom directory) and relaunches it.
   - Confirm `Caron.app` is now **1.0.0 (build 100)** and **Accessibility permission remains valid** without re-granting.
   - Confirm `~/.config/caron/init.{zsh,bash,fish}` auto-updates on launch (via `ShellIntegrationManager.syncInstalledScripts()`) and open terminal tabs pick it up on the next prompt.

---

## 4. Accessibility Permission Across Updates & 1-Year Certificate Renewal

macOS TCC stores Accessibility permission using an app's **Designated Requirement** (`codesign -d -r - Caron.app`), not its version number or CDHash alone:

- **Normal Sparkle updates (`1.0.0` → `1.0.1` → `1.1.0`) with the same certificate:**
  The bundle identifier (`dev.caron.app`) and signing certificate match the existing Designated Requirement, so **Accessibility permission stays valid automatically** after Sparkle replaces and relaunches `Caron.app`.
- **When an `"Apple Development"` certificate is renewed after 1 year:**
  - Free/personal Apple Development certificates expire every 12 months.
  - Because the Designated Requirement for Apple Development pins `identifier "dev.caron.app"` + the Apple developer leaf OID + your **Apple Team ID (`subject.OU`)**, renewing the certificate under the **same Apple ID / Team ID** preserves the Designated Requirement and Accessibility trust continues working.
  - **When Accessibility WILL need a one-time refresh:** if the release switches certificate type (for example, migrating from `"Apple Development"` to `"Developer ID Application"`, whose leaf OID differs), changes Team ID, or falls back to ad-hoc signing (`-`). When that happens, Caron's `AccessibilityStaleDetector` automatically detects the mismatch on launch and displays the **− (remove) / + (re-add)** instructions in the Setup Assistant.
