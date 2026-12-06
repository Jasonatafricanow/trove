cask "trove" do
  # Stamped by tools/release_mac_dmg.sh
  version "0.9.5"

  on_arm do
    sha256 "601d476f02445fd75f189c38484b5dcf9e6d5a4b1518a8fbb51cd9c7f83db0eb"
    depends_on macos: ">= :sequoia"

    url "https://github.com/RAINAZE/trove/releases/download/v#{version}/Trove-#{version}-arm64.dmg"

    livecheck do
      url "https://github.com/RAINAZE/trove/releases/latest/download/appcast.json"
      strategy :json do |json|
        json.dig("latest", "version")
      end
    end
  end

  on_intel do
    sha256 "e427db25aba92f1cf5bdd1607e76cce875e8a84b691e93eb1f5a5d7f2b515e55"
    depends_on macos: ">= :ventura"

    url "https://github.com/RAINAZE/trove/releases/download/v#{version}/Trove-#{version}-x86_64.dmg"

    livecheck do
      url "https://github.com/RAINAZE/trove/releases/latest/download/appcast-x86_64.json"
      strategy :json do |json|
        json.dig("latest", "version")
      end
    end
  end

  name "Trove"
  desc "Native macOS visual asset manager with Metal 120Hz canvas and local AI"
  homepage "https://github.com/RAINAZE/trove"

  auto_updates true

  app "Trove.app"
  binary "#{appdir}/Trove.app/Contents/MacOS/trove"

  uninstall quit: "com.trove.native"

  zap trash: [
    "~/Library/Application Support/Trove",
    "~/Library/Caches/com.trove.native",
    "~/Library/Preferences/com.trove.native.plist",
    "~/Library/Saved Application State/com.trove.native.savedState",
  ]

  caveats <<~EOS
    The bundled `trove` CLI has been linked into your PATH from:
      #{appdir}/Trove.app/Contents/MacOS/trove

    Note: `brew uninstall --zap trove` removes application state/caches only and
    never deletes your `.trovelib` libraries or In-Place media directories.
  EOS
end
