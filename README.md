# Wheel Inertia（惯性滚轮）

给普通鼠标滚轮加上触控板式的惯性：滚轮甩一下，内容继续滑并平滑减速，而不是一格一格停住。

- macOS 13+ / arm64
- Swift + AppKit，菜单栏常驻（`LSUIElement`，无 Dock 图标）
- 只处理**鼠标滚轮**（`kCGScrollWheelEventIsContinuous == 0`）；触控板事件原样放行
- MIT

## 构建与运行

```sh
./build.sh
open "Wheel Inertia.app"
```

产物：`Wheel Inertia.app`（ad-hoc 签名）。可单独验证：

```sh
plutil -lint Info.plist
codesign -dv "Wheel Inertia.app"
"Wheel Inertia.app/Contents/MacOS/WheelInertia" --self-test
```

`--self-test` 只跑纯逻辑（物理积分、打断、倍率、合成事件字段），不创建 `NSApplication`，不需要辅助功能权限。

## 首次授权

1. 启动后菜单栏出现鼠标图标。点它，第一行是 `⚠️ 未获辅助功能权限 — 点此授权`。
2. 点击后会弹出系统授权提示，并打开 **系统设置 › 隐私与安全性 › 辅助功能**；在列表里打开 **Wheel Inertia**。
3. App 每 2 秒检查一次权限，授权后自动创建事件 tap，菜单显示 `✅ 辅助功能已授权`。

撤销权限同样会自动降级：停掉惯性、销毁 tap、菜单回到未授权状态，不会崩溃。

## 菜单

| 项目 | 说明 |
| --- | --- |
| 启用惯性滚动 | 关闭后立刻停止惯性并销毁事件 tap，完全不拦截事件 |
| 速度倍率 | 0.50×–3.00×，只影响下一次物理滚轮产生的初速 |
| 衰减（每帧） | 0.85–0.98，默认 0.94；越大滑得越远 |
| 停止阈值 | 1–100 点/秒，低于该速度即停止 |
| 恢复默认 | 启用、速度 1.0×、衰减 0.94、阈值 10 点/秒 |

设置保存在 `UserDefaults`（bundle id `local.wheel-inertia`），重启保留。

## 算法

- 物理滚轮事件按「行增量」归一为滚轮格；140 ms 内同向事件叠加冲量，反向或间隔过久则重开手势。
- 初速 = 格数 × 500 点/秒 × 倍率（上限 4000 点/秒）。
- 120 Hz 定时器每帧 `v *= decay`，合成事件使用：
  - `kCGScrollWheelEventIsContinuous = 1`
  - `kCGScrollWheelEventPointDeltaAxis1`（像素）与 `kCGScrollWheelEventFixedPtDeltaAxis1`
  - `kCGScrollWheelEventMomentumPhase`：`began(1)` → `changed(2)` → `ended(3)`
- 合成事件同时写入 `kCGEventSourceUserData` 魔数和 `kCGEventSourceUserID` 标记；事件 tap 看到任一标记就直接放行，绝不二次处理。
- 物理事件始终原样放行，所以不拖尾时（关闭开关 / 触控板 / 已是系统平滑滚动）行为与系统完全一致。

## 真鼠标试法（只能人工验）

**先退出 Mos / SmoothScroll / Mac Mouse Fix 等同样做平滑的工具**，否则两套平滑会互相打架，手感无法判断。

1. 打开一个可滚动长页面（Safari 长网页、Preview 里的多页 PDF、Finder 长列表均可），把指针放在内容上。
2. 用鼠标滚轮**快速拨一两格后立刻停手**（像在触控板上甩一下）。
3. 期望：内容先跟随滚轮走一格，然后继续同方向平滑滑动约 0.5–1 秒并逐渐减速，最后停住；反向拨轮应立即反向，不拖尾。
4. 换触控板滚动：应完全保持系统原生的手感，没有额外惯性、没有卡顿。
5. 菜单里关掉「启用惯性滚动」：再拨轮应立即恢复成一格一格，且 App 不再拦截任何滚动。

若没有惯性：先确认菜单第一行是 `✅ 辅助功能已授权`；再确认系统设置里 Wheel Inertia 的开关是开的（重新构建后 ad-hoc 签名会变，TCC 可能要求重新授权）。

## 已知坑

- **某些 App 不认合成 momentum 事件**：Electron/游戏/远程桌面/部分 Java 应用可能忽略合成滚动或表现异常；这是目标 App 自己的事件处理差异，不是本工具能修的。
- **与 Mos / SmoothScroll / Mac Mouse Fix 冲突**：都会改写滚轮事件，必须只留一个。
- **ad-hoc 签名 + TCC**：每次重新构建 `Wheel Inertia.app` 的代码签名都会变，辅助功能授权可能失效；到系统设置里删掉旧条目再重新添加即可。
- **安全输入 / 全屏独占应用**：事件 tap 可能收不到事件；此时惯性自然不生效，也不会影响原系统滚动。
- **远程控制 / 虚拟机**：注入的滚轮事件可能被视为连续或非连续，取决于宿主；未做特殊适配。
- 只处理垂直轴（axis1）；横向滚轮不产生惯性。

## 明确不做

每应用规则、滚轮反向、平滑普通滚动（不拖尾时保持系统原样）、滚到底循环、手势录制、快捷键。

## License

MIT，见 [LICENSE](LICENSE)。
