# Draft cask for the ychani/homebrew-tap repository (Casks/previewmd.rb).
# On each release: bump `version`, then set `sha256` to the output of
#   shasum -a 256 dist/PreviewMD-<version>.dmg
cask "previewmd" do
  version "0.5.3"
  sha256 "571b3c28a64bc8346cb57dcda6ae288b10821dd706eabafe486111a997a0ceb9"

  url "https://github.com/ychani/PreviewMD/releases/download/v#{version}/PreviewMD-#{version}.dmg"
  name "PreviewMD"
  desc "Markdown reader with a Quick Look extension"
  homepage "https://github.com/ychani/PreviewMD"

  depends_on macos: :ventura # i.e. macOS 13 or later

  app "PreviewMD.app"

  zap trash: [
    "~/Library/Caches/com.narnarlabs.previewmd",
    "~/Library/Containers/com.narnarlabs.previewmd.quicklook",
    "~/Library/HTTPStorages/com.narnarlabs.previewmd",
    "~/Library/Preferences/com.narnarlabs.previewmd.plist",
    "~/Library/Saved Application State/com.narnarlabs.previewmd.savedState",
    "~/Library/WebKit/com.narnarlabs.previewmd",
  ]
end
