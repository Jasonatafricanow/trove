cask "trove" do
  arch arm: "arm64"

  # Synced by tools/sync_version.py; stamped with release SHA-256 & URLs by tools/release_mac_dmg.sh
  # (do NOT use `sha256 :no_check` in published taps).
  version "0.9.0"
  sha256 "REPLACE_WITH_RELEASE_DMG_SHA256"

  # Parameterized via TROVE_RELEASE_BASE_URL (or stamped statically into dist/release/trove.rb by release_mac_dmg.sh)
  release_base = ENV.fetch("TROVE_RELEASE_BASE_URL", "https://github.com/OWNER/trove/releases").chomp("/")
  homepage_url = release_base.sub(%r{/releases\z}, "")

  url "#{release_base}/download/v#{version}/Trove-#{version}-#{arch}.dmg"
  name "Trove"
  desc "Native Apple Silicon visual asset manager with Metal 120Hz canvas and local AI"
  homepage homepage_url

  livecheck do
    url "#{release_base}/latest/download/appcast.json"
    strategy :json do |json|
      json.dig("latest", "version")
    end
  end

  auto_updates false
  depends_on macos: ">= :sequoia"
  depends_on arch: :arm64

  app "Trove.app"

  zap trash: [
    "~/Library/Application Support/Trove",
    "~/Library/Caches/com.trove.native",
    "~/Library/Preferences/com.trove.native.plist",
    "~/Library/Saved Application State/com.trove.native.savedState",
  ]
end
