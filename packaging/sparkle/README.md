# Sparkle Public EdDSA Key (`packaging/sparkle/`)

This directory holds **only the public** Ed25519 key used by Sparkle to verify updates:

- `public-ed-key.txt` — generated once by running `Scripts/sparkle-setup-keys.sh` on the maintainer's Mac and committed to git. It is safe to publish (it can only verify signatures, never create them).
- **Private key:** generated and stored exclusively in the maintainer's macOS Login Keychain (backed up in a password manager). **Never commit any private key file to this repository.**

`Scripts/bundle-app.sh` automatically reads `packaging/sparkle/public-ed-key.txt` and embeds it into `Caron.app/Contents/Info.plist` under `SUPublicEDKey`. `Scripts/release.sh` requires both this public key and the matching private key (from Keychain or `CARON_SPARKLE_PRIVATE_KEY_FILE`) to sign `appcast.xml` via Sparkle's `generate_appcast`.
