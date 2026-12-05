# 未公证分发：安装时必须加 --no-quarantine。
# 完整命令：brew install --cask --no-quarantine glide
cask "glide" do
  version "1.0"
  sha256 "1182c33f7c8fd42f972fa30651aec6aeb288d837dba25b04a0c45b62d575935d"

  url "https://github.com/Axingat/Glide/releases/download/v#{version}/Glide-#{version}.zip"
  name "Glide"
  desc "按住鼠标键拖动模拟触控板滑动的菜单栏工具"
  homepage "https://github.com/Axingat/Glide"

  depends_on macos: ">= :ventura"

  app "Glide.app"

  uninstall quit: "local.glide"

  zap trash: [
    "~/Library/Preferences/local.glide.plist",
  ]
end
