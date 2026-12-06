# Glide

按住一个可配置的鼠标键或键盘键拖动，即可像触控板一样双轴滚动，松手后带惯性。菜单栏常驻，普通鼠标滚轮原样放行。

- **2D 平移 + 惯性**：按住触发键上下左右拖动，松手后两轴各自减速。
- **复制 / 粘贴**：按住左键轻点右键复制，按住右键轻点左键粘贴。
- **缩放**：按住右键滚动滚轮，或改用 ⌘+滚轮。
- **触发键可配**：鼠标右键、中键、后退、前进，或自定义任意鼠标键/键盘键。
- **普通滚轮不处理**：不拦截、不合成、不加惯性。

macOS 13 (Ventura)+ / Apple 芯片 (arm64)。

## 安装

### Homebrew

```bash
brew tap Axingat/glide
brew trust axingat/glide
brew install --cask glide-scroll
xattr -dr com.apple.quarantine /Applications/Glide.app
```

### 手动

1. 从 [Releases](https://github.com/Axingat/Glide/releases/latest) 下载 `Glide-1.2.zip` 并解压。
2. 把 `Glide.app` 拖进「应用程序」。
3. 首次打开：右键 App →「打开」，或到「系统设置 › 隐私与安全性」点「仍要打开」（未公证）。

装完后，须在 **系统设置 › 隐私与安全性 › 辅助功能** 勾选 Glide，否则无法使用。

开发与构建说明见 [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)。

## License

MIT，见 [LICENSE](LICENSE)。
