# 未公证分发：Homebrew 7 已移除 --no-quarantine，安装后按下述 caveats 清 quarantine。
cask "glide-scroll" do
  version "1.3"
  sha256 "823eec7a88aed690e4a14009006706cc6197a47da243cf119530d7f1ec2592a8"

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

  caveats <<~EOS
    未公证：首次打开前执行
      xattr -dr com.apple.quarantine /Applications/Glide.app
    或在「系统设置 › 隐私与安全性」点「仍要打开」。
    之后到「隐私与安全性 › 辅助功能」勾选 Glide。
  EOS
end
