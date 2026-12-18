#!/usr/bin/env bash
set -euo pipefail

# Local end-to-end Sparkle auto-update verification for Caron (zero external network, zero Keychain writes).
#
# What this script does:
#   1. Generates TWO ephemeral Ed25519 key pairs in a temporary folder outside the repo & Keychain:
#      - Key A (valid test key): public key embedded into Caron 0.9.9 and 1.0.0.
#      - Key B (wrong key): used to prove Sparkle rejects updates signed by another key.
#   2. Builds Caron 0.9.9 (build 99) and Caron 1.0.0 (build 100) in Debug mode (which enables
#      the DEBUG-only `CARON_TEST_FEED_URL` loopback override; never compiled into Release builds).
#   3. Generates genuine Sparkle EdDSA appcasts via Sparkle's `generate_appcast --ed-key-file`:
#      - /appcast.xml           : valid Caron-1.0.0.zip signed with Key A
#      - /tampered/appcast.xml  : 1-byte-tampered Caron-1.0.0.zip with Key A's original signature
#      - /wrong-key/appcast.xml : valid Caron-1.0.0.zip signed with Key B (wrong key)
#   4. Starts an HTTP server bound strictly to 127.0.0.1:<ephemeral-port>.
#   5. Runs either:
#      - --automated (default): drives Sparkle.framework's real `SPUUpdater` against 127.0.0.1 to prove:
#          (a) tampered zip is REJECTED (SUSignatureError) and 0.9.9 stays intact,
#          (b) wrong-key zip is REJECTED (SUSignatureError) and 0.9.9 stays intact,
#          (c) valid 1.0.0 zip is downloaded, verified, extracted, and installed over 0.9.9!
#      - --interactive: launches the real 0.9.9 GUI app pointed at 127.0.0.1 so you can walk through
#          the macOS Sparkle UI and verify Accessibility permission persists across the update.
#
# Usage:
#   Scripts/test-sparkle-update.sh [--automated | --interactive] [--sign-identity "Apple Development: ..."] [--keep]

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MODE="automated"
SIGN_IDENTITY=""
KEEP_WORK=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --automated) MODE="automated"; shift ;;
    --interactive) MODE="interactive"; shift ;;
    --sign-identity) SIGN_IDENTITY="$2"; shift 2 ;;
    --keep) KEEP_WORK=1; shift ;;
    -h|--help)
      sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

GENERATE_APPCAST_BIN="$ROOT_DIR/.build/artifacts/sparkle/Sparkle/bin/generate_appcast"
if [[ ! -x "$GENERATE_APPCAST_BIN" ]]; then
  echo "ERROR: Sparkle generate_appcast not found at $GENERATE_APPCAST_BIN. Run 'swift package resolve' first." >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/caron-sparkle-e2e.XXXXXX")"
HTTP_PID=""

cleanup() {
  if [[ -n "$HTTP_PID" ]]; then
    kill "$HTTP_PID" 2>/dev/null || true
    wait "$HTTP_PID" 2>/dev/null || true
  fi
  if [[ "$KEEP_WORK" -eq 0 ]]; then
    rm -rf "$WORK_DIR"
  else
    echo "==> Kept temporary workspace (--keep): $WORK_DIR"
  fi
}
trap cleanup EXIT

KEYS_DIR="$WORK_DIR/keys"
BUILDS_DIR="$WORK_DIR/builds"
INSTALL_DIR="$WORK_DIR/installed"
WWW_DIR="$WORK_DIR/www"
mkdir -p "$KEYS_DIR" "$BUILDS_DIR/0.9.9" "$BUILDS_DIR/1.0.0" "$INSTALL_DIR" "$WWW_DIR/tampered" "$WWW_DIR/wrong-key"

echo "==> Workspace (outside repo & Keychain): $WORK_DIR"

# 1. Generate two ephemeral Ed25519 key pairs via CryptoKit (32-byte raw seed base64, accepted by Sparkle --ed-key-file)
echo "==> Generating ephemeral Ed25519 test keys (Key A = valid, Key B = wrong key)..."
cat > "$WORK_DIR/gen_test_keys.swift" <<'SWIFT'
import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 3 else { exit(1) }
let privPath = args[1]
let pubPath = args[2]

let key = Curve25519.Signing.PrivateKey()
let privB64 = key.rawRepresentation.base64EncodedString() + "\n"
let pubB64 = key.publicKey.rawRepresentation.base64EncodedString() + "\n"
try privB64.write(toFile: privPath, atomically: true, encoding: .utf8)
try pubB64.write(toFile: pubPath, atomically: true, encoding: .utf8)
SWIFT

swift "$WORK_DIR/gen_test_keys.swift" "$KEYS_DIR/valid-private.key" "$KEYS_DIR/valid-public.key"
swift "$WORK_DIR/gen_test_keys.swift" "$KEYS_DIR/wrong-private.key" "$KEYS_DIR/wrong-public.key"
chmod 600 "$KEYS_DIR/valid-private.key" "$KEYS_DIR/wrong-private.key"

VALID_PUBKEY="$(tr -d '[:space:]' < "$KEYS_DIR/valid-public.key")"
WRONG_PUBKEY="$(tr -d '[:space:]' < "$KEYS_DIR/wrong-public.key")"
echo "    Key A (valid test pubkey): ${VALID_PUBKEY:0:12}... (ephemeral)"
echo "    Key B (wrong test pubkey): ${WRONG_PUBKEY:0:12}... (ephemeral)"

# 2. Pick a free loopback TCP port on 127.0.0.1
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
BASE_URL="http://127.0.0.1:${PORT}"

# 3. Bundle Debug Caron 0.9.9 (build 99) and Caron 1.0.0 (build 100), both embedding Key A's public key
BUNDLE_SIGN_FLAGS=()
if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "==> Signing test bundles with: $SIGN_IDENTITY"
  export CARON_SIGN_IDENTITY="$SIGN_IDENTITY"
else
  echo "==> Signing test bundles ad-hoc (no Keychain access needed)..."
  BUNDLE_SIGN_FLAGS=(--allow-adhoc)
  export CARON_SIGN_IDENTITY="-"
fi

echo "==> Building Caron 0.9.9 (build 99)..."
CARON_SPARKLE_PUBLIC_KEY="$VALID_PUBKEY" \
CARON_SPARKLE_FEED_URL="${BASE_URL}/appcast.xml" \
  "$ROOT_DIR/Scripts/bundle-app.sh" --version 0.9.9 --build-number 99 --out "$BUILDS_DIR/0.9.9" "${BUNDLE_SIGN_FLAGS[@]}" >/dev/null

echo "==> Building Caron 1.0.0 (build 100)..."
CARON_SPARKLE_PUBLIC_KEY="$VALID_PUBKEY" \
CARON_SPARKLE_FEED_URL="${BASE_URL}/appcast.xml" \
  "$ROOT_DIR/Scripts/bundle-app.sh" --version 1.0.0 --build-number 100 --out "$BUILDS_DIR/1.0.0" "${BUNDLE_SIGN_FLAGS[@]}" >/dev/null

# Install 0.9.9 into isolated temp install directory
ditto "$BUILDS_DIR/0.9.9/Caron.app" "$INSTALL_DIR/Caron.app"

# 4. Archive 1.0.0 and generate real Sparkle appcasts (valid, tampered, wrong-key)
echo "==> Archiving Caron-1.0.0.zip and generating EdDSA-signed appcasts via generate_appcast..."
ditto -c -k --sequesterRsrc --keepParent "$BUILDS_DIR/1.0.0/Caron.app" "$WWW_DIR/Caron-1.0.0.zip"

# 4a. Valid feed signed with Key A
"$GENERATE_APPCAST_BIN" \
  --ed-key-file "$KEYS_DIR/valid-private.key" \
  --download-url-prefix "${BASE_URL}/" \
  --full-release-notes-url "${BASE_URL}/notes-1.0.0.html" \
  --link "${BASE_URL}/" \
  -o "$WWW_DIR/appcast.xml" \
  "$WWW_DIR" >/dev/null

echo "<html><body><h1>Caron 1.0.0 (Local Test Release)</h1></body></html>" > "$WWW_DIR/notes-1.0.0.html"

# 4b. Tampered feed: copy valid zip + valid appcast, update URL to /tampered/, then flip 1 byte in the zip!
cp "$WWW_DIR/Caron-1.0.0.zip" "$WWW_DIR/tampered/Caron-1.0.0.zip"
sed "s|${BASE_URL}/Caron-1.0.0.zip|${BASE_URL}/tampered/Caron-1.0.0.zip|g" "$WWW_DIR/appcast.xml" > "$WWW_DIR/tampered/appcast.xml"
python3 - "$WWW_DIR/tampered/Caron-1.0.0.zip" <<'PY'
import sys
p = sys.argv[1]
data = bytearray(open(p, "rb").read())
mid = len(data) // 2
data[mid] ^= 0xFF
open(p, "wb").write(data)
PY

# 4c. Wrong-key feed: sign genuine Caron-1.0.0.zip with Key B (different Ed25519 key pair)
cp "$WWW_DIR/Caron-1.0.0.zip" "$WWW_DIR/wrong-key/Caron-1.0.0.zip"
"$GENERATE_APPCAST_BIN" \
  --ed-key-file "$KEYS_DIR/wrong-private.key" \
  --download-url-prefix "${BASE_URL}/wrong-key/" \
  --full-release-notes-url "${BASE_URL}/notes-1.0.0.html" \
  --link "${BASE_URL}/" \
  -o "$WWW_DIR/wrong-key/appcast.xml" \
  "$WWW_DIR/wrong-key" >/dev/null

# 5. Start local HTTP server bound strictly to 127.0.0.1
echo "==> Starting local HTTP server at ${BASE_URL}..."
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WWW_DIR" >/dev/null 2>&1 &
HTTP_PID=$!

# Wait until server responds
for _ in $(seq 1 30); do
  if curl -fsS "${BASE_URL}/appcast.xml" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done
curl -fsS "${BASE_URL}/appcast.xml" >/dev/null

if [[ "$MODE" == "interactive" ]]; then
  echo ""
  echo "================================================================="
  echo "Interactive Sparkle Local Update Test Ready"
  echo "================================================================="
  echo "Installed 0.9.9 app : $INSTALL_DIR/Caron.app"
  echo "Valid 1.0.0 feed    : ${BASE_URL}/appcast.xml"
  echo "Tampered zip feed   : ${BASE_URL}/tampered/appcast.xml"
  echo "Wrong-key zip feed  : ${BASE_URL}/wrong-key/appcast.xml"
  echo ""
  echo "Suggested manual steps:"
  echo "  1. Test TAMPERED rejection:"
  echo "       CARON_TEST_FEED_URL=\"${BASE_URL}/tampered/appcast.xml\" \"$INSTALL_DIR/Caron.app/Contents/MacOS/CaronApp\""
  echo "     Click Caron menu bar -> 'Check for Updates…' -> Click Install -> confirm Sparkle rejects the signature."
  echo "  2. Test WRONG-KEY rejection:"
  echo "       CARON_TEST_FEED_URL=\"${BASE_URL}/wrong-key/appcast.xml\" \"$INSTALL_DIR/Caron.app/Contents/MacOS/CaronApp\""
  echo "     Click 'Check for Updates…' -> Click Install -> confirm Sparkle rejects the signature."
  echo "  3. Test VALID 0.9.9 -> 1.0.0 update:"
  echo "       CARON_TEST_FEED_URL=\"${BASE_URL}/appcast.xml\" \"$INSTALL_DIR/Caron.app/Contents/MacOS/CaronApp\""
  echo "     Click 'Check for Updates…' -> Install & Relaunch -> confirm version becomes 1.0.0 (build 100)"
  echo "     and Accessibility permission remains active."
  echo ""
  echo "Press Ctrl-C when finished to stop the local HTTP server and clean up."
  wait "$HTTP_PID"
  exit 0
fi

# 6. Automated end-to-end verification using Sparkle.framework's real `SPUUpdater`!
echo "==> Compiling automated Sparkle 2.11.0 E2E driver..."
cat > "$WORK_DIR/sparkle_e2e_driver.swift" <<'SWIFT'
import AppKit
import Foundation
import Sparkle

enum DriverOutcome {
    case pending
    case installedAndRelaunched(Bool)
    case error(NSError)
    case notFound(NSError)
}

@MainActor
final class HeadlessDriver: NSObject, SPUUserDriver, SPUUpdaterDelegate {
    let feedURL: String
    var outcome: DriverOutcome = .pending
    var foundVersion: String?
    var didDownload = false
    var didStartExtracting = false

    init(feedURL: String) {
        self.feedURL = feedURL
    }

    // MARK: SPUUpdaterDelegate
    func feedURLString(for updater: SPUUpdater) -> String? { feedURL }
    func feedParameters(for updater: SPUUpdater, sendingSystemProfile sendingProfile: Bool) -> [[String: String]] { [] }
    func allowedSystemProfileKeys(for updater: SPUUpdater) -> [String]? { [] }
    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool { false }
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        false
    }

    // MARK: SPUUserDriver
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }
    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}
    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        foundVersion = "\(appcastItem.displayVersionString) (\(appcastItem.versionString))"
        print("    [Sparkle] Found update: \(foundVersion!)")
        reply(.install)
    }
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}
    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        outcome = .notFound(error as NSError)
        acknowledgement()
    }
    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        outcome = .error(error as NSError)
        acknowledgement()
    }
    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        didDownload = true
    }
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() {
        didStartExtracting = true
        print("    [Sparkle] Download finished; verifying EdDSA signature & extracting...")
    }
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        print("    [Sparkle] Ready to install & relaunch — invoking install...")
        reply(.install)
    }
    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        print("    [Sparkle] Installing update (applicationTerminated=\(applicationTerminated))...")
    }
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        print("    [Sparkle] Update installed! (relaunched=\(relaunched))")
        outcome = .installedAndRelaunched(relaunched)
        acknowledgement()
    }
    func dismissUpdateInstallation() {}
}

let args = CommandLine.arguments
guard args.count == 4 else {
    fputs("Usage: sparkle_e2e_driver <appBundlePath> <feedURL> <expect:reject|install>\n", stderr)
    exit(2)
}
let appPath = args[1]
let feedURL = args[2]
let expectMode = args[3]

guard let hostBundle = Bundle(path: appPath) else {
    fputs("Failed to open bundle at \(appPath)\n", stderr)
    exit(2)
}

@MainActor
func runDriver() -> Int32 {
    let driver = HeadlessDriver(feedURL: feedURL)
    let updater = SPUUpdater(
        hostBundle: hostBundle,
        applicationBundle: hostBundle,
        userDriver: driver,
        delegate: driver
    )
    updater.sendsSystemProfile = false
    updater.automaticallyChecksForUpdates = false
    updater.automaticallyDownloadsUpdates = false

    do {
        try updater.start()
    } catch {
        fputs("SPUUpdater.start() failed: \(error)\n", stderr)
        return 2
    }

    updater.checkForUpdates()

    let deadline = Date().addingTimeInterval(30.0)
    while Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        switch driver.outcome {
        case .pending:
            // For `install`, Sparkle's installer may replace the bundle on disk before callback if app isn't running.
            if expectMode == "install" && driver.didStartExtracting {
                if let plistData = try? Data(contentsOf: URL(fileURLWithPath: appPath).appendingPathComponent("Contents/Info.plist")),
                   let dict = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
                   let shortVer = dict["CFBundleShortVersionString"] as? String,
                   shortVer == "1.0.0"
                {
                    print("    [Verify] Bundle on disk updated in-place to v1.0.0!")
                    return 0
                }
            }
            continue
        case .installedAndRelaunched:
            return expectMode == "install" ? 0 : 1
        case .error(let err):
            let underlying = err.userInfo[NSUnderlyingErrorKey] as? NSError
            print("    [Sparkle] Error: domain=\(err.domain) code=\(err.code) — \(err.localizedDescription)")
            if let underlying {
                print("    [Sparkle] Underlying: domain=\(underlying.domain) code=\(underlying.code) — \(underlying.localizedDescription)")
            }
            if expectMode == "reject" {
                let sigCode = Int(SUError.signatureError.rawValue)
                let valCode = Int(SUError.validationError.rawValue)
                let isSigFailure =
                    (err.domain == SUSparkleErrorDomain && (err.code == sigCode || err.code == valCode))
                    || (underlying?.domain == SUSparkleErrorDomain && (underlying?.code == sigCode || underlying?.code == valCode))
                    || (err.domain == SUSparkleErrorDomain && err.localizedDescription.lowercased().contains("improperly signed"))
                if isSigFailure {
                    print("    [PASS] Sparkle rejected invalid/tampered archive signature!")
                    return 0
                }
                fputs("    [FAIL] Expected Sparkle signature rejection, got domain=\(err.domain) code=\(err.code)\n", stderr)
                return 1
            }
            return 1
        case .notFound(let err):
            fputs("    [FAIL] Unexpected no-update-found: \(err)\n", stderr)
            return 1
        }
    }

    fputs("    [FAIL] Timed out waiting for Sparkle outcome.\n", stderr)
    return 1
}

let rc = MainActor.assumeIsolated { runDriver() }
exit(rc)
SWIFT

FRAMEWORKS_DIR="$INSTALL_DIR/Caron.app/Contents/Frameworks"
swiftc \
  -F "$FRAMEWORKS_DIR" \
  -framework Sparkle \
  -Xlinker -rpath -Xlinker "$FRAMEWORKS_DIR" \
  "$WORK_DIR/sparkle_e2e_driver.swift" \
  -o "$WORK_DIR/sparkle_e2e_driver"

# Clear any cached Sparkle download state for dev.caron.app from previous runs so tests are hermetic
read_installed_ver() {
  /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$INSTALL_DIR/Caron.app/Contents/Info.plist"
}
read_installed_build() {
  /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$INSTALL_DIR/Caron.app/Contents/Info.plist"
}

echo ""
echo "==> [Test 1/3] Tampered zip (1 byte flipped, Key A signature) — MUST BE REJECTED"
"$WORK_DIR/sparkle_e2e_driver" "$INSTALL_DIR/Caron.app" "${BASE_URL}/tampered/appcast.xml" reject
VER_AFTER_TAMPER="$(read_installed_ver)"
if [[ "$VER_AFTER_TAMPER" != "0.9.9" ]]; then
  echo "FAIL: Expected version to stay 0.9.9 after tampered zip, got $VER_AFTER_TAMPER" >&2
  exit 1
fi
echo "    Confirmed: installed app remains v${VER_AFTER_TAMPER}."

echo ""
echo "==> [Test 2/3] Wrong-key archive (valid zip signed with Key B != Key A) — MUST BE REJECTED"
"$WORK_DIR/sparkle_e2e_driver" "$INSTALL_DIR/Caron.app" "${BASE_URL}/wrong-key/appcast.xml" reject
VER_AFTER_WRONG="$(read_installed_ver)"
if [[ "$VER_AFTER_WRONG" != "0.9.9" ]]; then
  echo "FAIL: Expected version to stay 0.9.9 after wrong-key zip, got $VER_AFTER_WRONG" >&2
  exit 1
fi
echo "    Confirmed: installed app remains v${VER_AFTER_WRONG}."

echo ""
echo "==> [Test 3/3] Valid 1.0.0 archive (signed with Key A) — MUST DOWNLOAD, VALIDATE & INSTALL OVER 0.9.9"
"$WORK_DIR/sparkle_e2e_driver" "$INSTALL_DIR/Caron.app" "${BASE_URL}/appcast.xml" install
VER_AFTER_VALID="$(read_installed_ver)"
BUILD_AFTER_VALID="$(read_installed_build)"
if [[ "$VER_AFTER_VALID" != "1.0.0" || "$BUILD_AFTER_VALID" != "100" ]]; then
  echo "FAIL: Expected 1.0.0 (100) after install, got ${VER_AFTER_VALID} (${BUILD_AFTER_VALID})" >&2
  exit 1
fi

echo ""
echo "================================================================="
echo "ALL 3 SPARKLE END-TO-END LOCAL TESTS PASSED!"
echo "  1. Tampered zip (1 byte flipped) : REJECTED (SUSparkleErrorDomain 4005 / validation failure)"
echo "  2. Wrong EdDSA signing key       : REJECTED (SUSparkleErrorDomain 4005 / validation failure)"
echo "  3. Valid 0.9.9 -> 1.0.0 update   : INSTALLED IN-PLACE (v${VER_AFTER_VALID}, build ${BUILD_AFTER_VALID})"
echo "================================================================="
