# 未公证分发：安装时必须加 --no-quarantine。
# 完整命令：brew install --cask --no-quarantine glide
cask "glide" do
  version "1.1"
  sha256 "f7fbf3af0bef218abb486c5753a12ede343389ce74f229287865ff9d94f638a9"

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
