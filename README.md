# Wheel Inertia（惯性滚轮 + 侧键横滚）

给普通鼠标加上触控板式手感：

1. **滚轮惯性**：滚轮甩一下，内容继续平滑滑动并减速，而不是一格一格停住。
2. **侧键横滚**：按住鼠标「后退」侧键 + 左右移动，模拟横向滑动；松手后接惯性尾巴。短按不动仍然触发浏览器后退。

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

`--self-test` 只跑纯逻辑（滚轮积分、打断、倍率、侧键平移状态机、合成事件字段），不创建 `NSApplication`，不需要辅助功能权限。

## 首次授权

1. 启动后菜单栏出现鼠标图标。点它，第一行是 `⚠️ 未获辅助功能权限 — 点此授权`。
2. 点击后会弹出系统授权提示，并打开 **系统设置 › 隐私与安全性 › 辅助功能**；在列表里打开 **Wheel Inertia**。
3. App 每 2 秒检查一次权限，授权后自动创建事件 tap，菜单显示 `✅ 辅助功能已授权`。

撤销权限同样会自动降级：停掉惯性/平移、销毁 tap、菜单回到未授权状态，不会崩溃。

## 菜单

| 项目 | 说明 |
| --- | --- |
| 启用 Wheel Inertia | 总开关。关闭后立刻停止惯性/平移并销毁事件 tap，完全不拦截任何事件 |
| 速度倍率 | 0.50×–3.00×，只影响下一次物理滚轮产生的初速 |
| 衰减（每帧） | 0.85–0.98，默认 0.94；越大滑得越远 |
| 停止阈值 | 1–100 点/秒，低于该速度即停止 |
| 后退键 buttonNumber | 哪个 `otherMouse` 键号被当作「后退」；常见 3 / 4 / 8 |
| 侧键灵敏度 | 鼠标移动 1 点对应横向滚动多少点，0.5×–3.0×，默认 1.25× |
| 侧键反向 | 翻转横向滚动方向；系统「自然滚动」或鼠标驱动可能让默认方向相反 |
| 恢复默认 | 总开关、滚轮参数、侧键键号/灵敏度/方向全部复位 |

设置保存在 `UserDefaults`（bundle id `local.wheel-inertia`），重启保留。

## 侧键横滚怎么用

1. **短按不动**（移动 < 3 点且 < 250 ms）：按下被吞掉，松开时把原来的后退点击重放一次，浏览器照旧后退。
2. **按住并左右移动**（超过 3 点）：进入平移模式，按移动方向合成横向滚动；向右移 = 向右滚（默认，可用「侧键反向」翻转）。
3. **松开**：发 `ended`；如果松手时还有速度，用与滚轮相同的 decay/阈值继续水平惯性。
4. **长按但零移动**（≥ 250 ms 仍 < 3 点）：按平移处理，发空的 `began/ended`，**不触发后退**。
5. **前进侧键及其他鼠标键**：完全不拦截、不合成。

### 确认后退键 buttonNumber

不同鼠标把后退键映射到 3、4、8 等不同 `buttonNumber`。菜单里先试 3 / 4 / 8；不确定时用探测模式：

```sh
"Wheel Inertia.app/Contents/MacOS/WheelInertia" --debug-buttons
```

先授权辅助功能（未授权时该模式会触发授权提示后退出）。然后在终端按一下鼠标「后退」侧键，会打印类似：

```
otherMouse down buttonNumber=3 location=(820.5, 512.0) clickState=1 sourcePID=... sourceState=... deviceID=0
```

把 `buttonNumber` 选进菜单。若你的键号不在 3/4/8 里：

```sh
defaults write local.wheel-inertia backButtonNumber -int 5
```

然后重启 App（菜单里 5 不会显示勾选，但会生效）。也可以用 `open "Wheel Inertia.app" --args --debug-buttons` 配合 `log stream --predicate 'process == "WheelInertia"' --info` 查看日志。

## 算法

### 滚轮惯性

- 物理滚轮事件按「行增量」归一为滚轮格；140 ms 内同向事件叠加冲量，反向或间隔过久则重开手势。
- 初速 = 格数 × 500 点/秒 × 倍率（上限 4000 点/秒）。
- 120 Hz 定时器每帧 `v *= decay`，合成事件使用 `kCGScrollWheelEventPointDeltaAxis1`、`kCGScrollWheelEventFixedPtDeltaAxis1`、`kCGScrollWheelEventIsContinuous = 1`、`kCGScrollWheelEventMomentumPhase`（`began` → `changed` → `ended`）。

### 侧键平移

- `otherMouseDown`（键号匹配）被吞掉并记录起点/时间；`otherMouseDragged`（以及平移模式中的 `mouseMoved`）按 `dx × 灵敏度` 合成水平事件。
- 平移阶段用 `kCGScrollWheelEventScrollPhase`：`began(1)` → `changed(2)` → `ended(4)`，`momentumPhase = 0`。
- 松手速度取最近 80 ms 的位移/时间；超过 40 点/秒才启动水平惯性，惯性阶段重新用 `momentumPhase`。
- 水平内部约定「向右为正」；CGEvent 的 `axis2` 正方向实际是向左，所以发事件时取反。`kCGScrollWheelEventPointDeltaAxis2` 与 `kCGScrollWheelEventFixedPtDeltaAxis2` 都会设置。
- 合成事件（以及重放的后退点击）都写入 `kCGEventSourceUserData` 魔数和 `kCGEventSourceUserID` 标记；事件 tap 看到任一标记就直接放行，绝不二次处理。
- 物理事件始终原样放行；触控板等连续事件出现时立刻停惯性。

## 真鼠标试法（只能人工验）

**先退出 Mos / SmoothScroll / Mac Mouse Fix 等同样做平滑的工具**，否则两套平滑/按键改写会互相打架。

### A. 滚轮惯性

1. 打开一个可滚动长页面（Safari 长网页、Preview 多页 PDF、Finder 长列表），把指针放在内容上。
2. 用滚轮**快速拨一两格后立刻停手**。
3. 期望：内容先跟随滚轮走一格，然后继续同方向平滑滑动约 0.5–1 秒并减速停住；反向拨轮立即反向。
4. 换触控板滚动：应完全保持原生手感，没有额外惯性。
5. 菜单关掉「启用 Wheel Inertia」：再拨轮应立即恢复一格一格，App 不再拦截任何事件。

### B. 侧键横滚

1. 打开一个可横向滚动的区域（Safari 宽网页/表格、Preview 横向 PDF、Finder 图标视图）。
2. 按住鼠标「后退」侧键不放，向右移动鼠标，再向左移动。
3. 期望：内容跟随左右移动横向滚动；松手后同方向再滑一小段并减速。
4. 快速短按后退键（不移动）：浏览器应照旧后退。
5. 按住后退键 + 移动 1 秒再松开：不应触发浏览器后退。
6. 按「前进」侧键：行为完全不变。
7. 若方向相反：菜单里打开「侧键反向」，或先确认系统「自然滚动」设置。

若完全没有反应：先确认菜单第一行是 `✅ 辅助功能已授权`；再用 `--debug-buttons` 确认后退键号；最后检查是否被 Mos 等工具占用。

## 已知坑

- **重放的后退点击在部分 App/驱动上可能不生效**：安全输入、远程桌面、某些游戏/Electron App 会过滤合成鼠标事件。按住期间浏览器也不会提前后退，必须等松手。
- **短按判定靠 3 点 / 250 ms**：手抖超过 3 点会被当成平移，长按超过 250 ms 则不会再触发后退。
- **某些 App 不认合成 momentum/scroll 事件**：Electron/游戏/远程桌面/部分 Java 应用可能忽略合成滚动或表现异常；这是目标 App 自己的事件处理差异。
- **与 Mos / SmoothScroll / Mac Mouse Fix 冲突**：都会改写滚轮/侧键事件，必须只留一个。
- **ad-hoc 签名 + TCC**：每次重新构建 `Wheel Inertia.app` 的代码签名都会变，辅助功能授权可能失效；到系统设置里删掉旧条目再重新添加即可。
- **安全输入 / 全屏独占应用**：事件 tap 可能收不到事件；此时不会拦截也不会合成，原生行为仍可用。
- **远程控制 / 虚拟机**：注入的滚轮事件可能被视为连续或非连续，取决于宿主；未做特殊适配。
- **鼠标移动事件开销**：启用后 tap 的 mask 包含 `mouseMoved`（侧键平移需要），普通移动会被逐事件检查后原样放行；不开平移时开销很小，但确实经过 tap。
- **键号配错**：如果把自己的「前进」键号填成后退键，前进键就会按后退逻辑处理；改回正确键号即可。

## 明确不做

每应用规则、滚轮反向、平滑普通滚动（不拖尾时保持系统原样）、滚到底循环、手势录制、快捷键。

## License

MIT，见 [LICENSE](LICENSE)。
