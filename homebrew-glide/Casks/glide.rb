# 未公证分发：安装时必须加 --no-quarantine。
# 完整命令：brew install --cask --no-quarantine glide
cask "glide" do
  version "1.1"
  sha256 "0b232d0f7b1e85870a480dbd45338b0fc00dc977d7b85c4f835a5209b17a4d39"

  url "https://github.com/Axingat/Glide/releases/download/v#{version}/Glide-#{version}.zip"
  name "Glide"
  desc "按住鼠标键拖动模拟触控板滑动的菜单栏工具"
  homepage "https://github.com/Axingat/Glide"

  depends_on macos: :ventura

  app "Glide.app"

  uninstall quit: "local.glide"

  zap trash: [
    "~/Library/Preferences/local.glide.plist",
  ]
end
