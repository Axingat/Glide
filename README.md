# Glide

# 用鼠标还原苹果触摸板的滚动和缩放手势
按住一个可配置的鼠标键或键盘键拖动，即可像触控板一样双轴滚动，松手后带惯性。菜单栏常驻，普通鼠标滚轮原样放行。

- **滚动**：按住指定键后移动鼠标模拟触摸板的滚动，带减速。松手后的惯性只留在触发它的窗口；鼠标移到其他窗口不会把剩余滚动带过去。
- **复制 / 粘贴**：按住左键轻点右键复制，按住右键轻点左键粘贴。复制成功有一次轻触觉；在 Terminal 等应用中使用完整的 ⌘C / ⌘V 合成按键。
- **缩放**：按住右键滚动滚轮，或改用 ⌘+滚轮。
- **触发键可配**：鼠标右键、中键、后退、前进，或自定义任意鼠标键/键盘键。
- **更新检测**：菜单显示当前版本，可手动检查 GitHub 最新 release；启动时每 24 小时自动检查一次，只有发现新版本才提示。

macOS 13 (Ventura)+ / Apple 芯片 (arm64)。

## 行为说明

- 惯性绑定松手时鼠标所在的窗口：即使鼠标已经移到别的窗口，剩余滚动仍只在原窗口继续；原窗口关闭、最小化或离开当前桌面时直接丢弃，绝不转投其他窗口。
- 复制/粘贴通过合成 Command+C / Command+V 实现，支持 Terminal 等依赖菜单快捷键的应用。
- 复制只在剪贴板真正变化时给一次轻度触觉与光标旁 ✓ 徽标；空选区、失败或取消都保持静默。

## 安装

### Homebrew

```bash
brew tap Axingat/glide
brew trust axingat/glide
brew install --cask glide-scroll
xattr -dr com.apple.quarantine /Applications/Glide.app
```

### 手动

1. 从 [Releases](https://github.com/Axingat/Glide/releases/latest) 下载 `Glide-1.3.zip` 并解压。
2. 把 `Glide.app` 拖进「应用程序」。
3. 首次打开：右键 App →「打开」，或到「系统设置 › 隐私与安全性」点「仍要打开」（未公证）。

装完后，须在 **系统设置 › 隐私与安全性 › 辅助功能** 勾选 Glide，否则无法使用。

开发与构建说明见 [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)。

## License

MIT，见 [LICENSE](LICENSE)。
