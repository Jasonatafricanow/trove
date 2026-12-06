cask "trove" do
  arch arm: "arm64"

  # Stamped by tools/release_mac_dmg.sh
  version "0.9.0"
  sha256 "8c7205e5ce30ec915e49ce50b36bbae06f99efbeea3f66f1aeea515bbf8a39d9"

  url "https://github.com/RAINAZE/trove/releases/download/v#{version}/Trove-#{version}-#{arch}.dmg"
  name "Trove"
  desc "Native Apple Silicon visual asset manager with Metal 120Hz canvas and local AI"
  homepage "https://github.com/RAINAZE/trove"

  livecheck do
    url "https://github.com/RAINAZE/trove/releases/latest/download/appcast.json"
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
