cask "caron" do
  version "1.0.0"
  # Replace with the SHA-256 printed by `Scripts/release.sh` (from Caron-1.0.0.zip.sha256)
  # before publishing this cask to https://github.com/ArturRSA19/homebrew-caron.
  sha256 "REPLACE_WITH_SHA256_FROM_RELEASE_ZIP"

  url "https://github.com/ArturRSA19/caron/releases/download/v#{version}/Caron-#{version}.zip",
      verified: "github.com/ArturRSA19/caron/"
  name "Caron"
  desc "Native local-only terminal autocomplete overlay for macOS"
  homepage "https://github.com/ArturRSA19/caron"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: ">= :sonoma"

  app "Caron.app"
  binary "#{appdir}/Caron.app/Contents/MacOS/caron"

  uninstall quit: "dev.caron.app"

  zap trash: [
    "~/.config/caron",
    "~/Library/Application Support/Caron",
    "~/Library/Caches/dev.caron.app",
    "~/Library/Preferences/dev.caron.app.plist",
  ]

  caveats <<~EOS
    To finish setting up Caron:
      1. Install the shell hook for your shell (creates a backup and asks for confirmation):
           caron install --shell zsh    # or: bash | fish
      2. Launch Caron and grant Accessibility permission in:
           System Settings -> Privacy & Security -> Accessibility
      3. If this release is not notarized with an Apple Developer ID certificate,
         macOS Gatekeeper may warn on first launch. Right-click /Applications/Caron.app
         and choose "Open" (or allow it in System Settings -> Privacy & Security).

    To uninstall shell hooks cleanly before removing the cask:
      caron uninstall
      brew uninstall --cask --zap caron
  EOS
end
