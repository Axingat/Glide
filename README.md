# Wheel Inertia（惯性滚轮 + 侧键 2D 平移）

给普通鼠标加上接近 iOS `UIScrollView` 的手感：

1. **滚轮惯性**：滚轮甩一下，内容按指数曲线继续滑并减速；不是固定的「每帧乘 0.94」。
2. **侧键 2D 平移**：按住鼠标「后退」侧键 + 上下/左右移动，模拟触控板双轴滚动；松手后两轴各自接同一套惯性。短按不动仍然触发浏览器后退。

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

`--self-test` 只跑纯逻辑（指数积分、60/120/240Hz 一致性、冲量、侧键状态机、合成事件字段），不创建 `NSApplication`，不需要辅助功能权限。

## 首次授权

1. 启动后菜单栏出现鼠标图标。点它，第一行是 `⚠️ 未获辅助功能权限 — 点此授权`。
2. 点击后会弹出系统授权提示，并打开 **系统设置 › 隐私与安全性 › 辅助功能**；在列表里打开 **Wheel Inertia**。
3. App 每 2 秒检查一次权限，授权后自动创建事件 tap，菜单显示 `✅ 辅助功能已授权`。

撤销权限同样会自动降级：停掉惯性/平移、销毁 tap、菜单回到未授权状态，不会崩溃。

## 菜单

| 项目 | 说明 |
| --- | --- |
| 启用 Wheel Inertia | 总开关。关闭后立刻停止惯性/平移并销毁事件 tap，完全不拦截任何事件 |
| 手感预设 | **标准 0.998 /ms**（默认）或 **快速 0.990 /ms**；越大滑得越远、越久 |
| 灵敏度（每格） | 每个滚轮格注入多少速度，0.10–2.00 pt/ms，默认 0.50 |
| 最大速度 | 惯性速度上限，2–16 pt/ms，默认 8（≈8000 pt/s） |
| 停止阈值 | 低于该速度即停，1–50 pt/s，默认 5 pt/s（=0.005 pt/ms） |
| 后退键 buttonNumber | 哪个 `otherMouse` 键号被当作「后退」；常见 3 / 4 / 8 |
| 侧键灵敏度（两轴） | 鼠标移动 1 点对应两轴各滚动多少点，0.5×–3.0×，默认 1.25× |
| 平移方向反转 | **默认关**。方向由系统「自然滚动」决定；打开后两轴同时反相 |
| 恢复默认 | 全部参数复位（标准档、0.50、8、5 pt/s、侧键默认） |

设置保存在 `UserDefaults`（bundle id `local.wheel-inertia`），重启保留。旧版的 `speedMultiplier` / `decay` 参数不再使用。

也可以用命令改隐藏参数（改完重启 App）：

```sh
defaults write local.wheel-inertia decelerationRate -float 0.99
defaults write local.wheel-inertia wheelSensitivity -float 0.35
defaults write local.wheel-inertia maxVelocity -float 8
defaults write local.wheel-inertia stopSpeed -float 5
defaults write local.wheel-inertia panDirectionInvert -bool true
```

## 物理模型（UIScrollView 语义）

- 速度单位 **pt/ms**；位移每帧由速度积分得到，不把 notch delta 直接当位移。
- 每个滚轮格注入速度冲量：`impulse = delta格数 × 灵敏度`（pt/ms）。
  - 同向连续滚轮事件累加冲量；反向立即换成新方向；`|v|` 封顶 `maxVelocity`。
  - 快滚时冲量在短时间内叠加，慢滚时上一格已经衰减，等效冲量更小。
- 指数衰减：`rate = 0.998 /ms`（标准）或 `0.990 /ms`（快速）。
- 每一帧用真实 `dt`（`CACurrentMediaTime` 差值，毫秒）：
  - `v ← v × rate^dt`
  - `Δ = v × (rate^dt − 1) / ln(rate)`
  - 若这帧跨过停止阈值 `|v| < 0.005 pt/ms`，位移只积分到精确停止时刻，然后停。
- 定时器只决定发事件的节奏（约 120 Hz）；物理不假设帧率。60/120/240 Hz 下同一条轨迹的总位移一致，自测已验证。
- 合成事件保持：`continuous=1`、像素单位 `PointDeltaAxis1/2`、momentum `began/changed/ended`、UserData 魔数 + owner 标记。
- 侧键平移是二维的：水平/垂直各一个独立 `InertiaEngine`，同一套 rate/阈值/封顶；哪个轴松手时有速度就滑哪个，两轴互不影响。
- 直接拖动阶段两轴都用 `scrollPhase` began→changed→ended（哪轴先动哪轴先 began）；松手速度从 pt/s 换算成 pt/ms。
- 方向读全局 `com.apple.swipescrolldirection`：1=自然。自然时鼠标上移 = 触控板双指上推方向，右移 = 内容跟手向左滚；缺键按自然=1。「平移方向反转」覆盖两轴。

### 参考数表（自测实际输出）

到 `0.005 pt/ms` 停止的总滑行：

| 预设 | 初速 | 总滑行 | 时长 |
| --- | --- | --- | --- |
| 标准 0.998/ms | 2.000 pt/ms | 996.5 pt | 2.99 s |
| 快速 0.990/ms | 2.000 pt/ms | 198.5 pt | 0.60 s |
| 标准 0.998/ms | 0.500 pt/ms（默认一格） | 247.3 pt | 2.30 s |

同样初速 2 pt/ms、300 ms 内，60/120/240 Hz 三档总位移均为 `451.066323 pt`（相对误差 < 0.5%）。

## 侧键 2D 平移怎么用

1. **短按不动**（移动 < 3 点且 < 250 ms）：按下被吞掉，松开时把原来的后退点击重放一次，浏览器照旧后退。
2. **按住并上下/左右移动**（超过 3 点）：进入 2D 平移模式，两轴各自合成连续滚动；方向跟随系统「自然滚动」，可用「平移方向反转」整体反相。
3. **松开**：两轴各发 `ended`；如果某轴还有速度，该轴用与滚轮相同的 rate/阈值/上限继续惯性，另一个轴不受影响。
4. **长按但零移动**（≥ 250 ms 仍 < 3 点）：按平移处理，两轴发空的 `began/ended`，**不触发后退**。
5. **前进侧键及其他鼠标键**：完全不拦截、不合成。

### 升级说明

「侧键反向」已改名为「平移方向反转」，使用新键 `panDirectionInvert`，**默认关**；方向改由系统自然滚动决定。旧的 `panReverse` / `settingsVersion` 不再读取，所以旧机器上持久化的旧值不会挡住新默认；其他设置不受影响。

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

然后重启 App。也可以用 `open "Wheel Inertia.app" --args --debug-buttons` 配合 `log stream --predicate 'process == "WheelInertia"' --info` 查看日志。

## 真鼠标试法（只能人工验）

**先退出 Mos / SmoothScroll / Mac Mouse Fix 等同样做平滑的工具**，否则两套平滑/按键改写会互相打架。

### A. 滚轮惯性

1. 打开一个可滚动长页面（Safari 长网页、Preview 多页 PDF、Finder 长列表），把指针放在内容上。
2. 用滚轮**快速拨一两格后立刻停手**。
3. 期望：
   - 标准档：单格会有明显的长尾（约 2.3 秒、250 点量级），快速连拨会更远；
   - 整体是「先快后慢」的指数减速，最后干净地停住，不是匀速拖很久；
   - 反向拨轮立即反向，新的冲量接管旧惯性。
4. 切成「快速」预设：同样力度应明显更短、更跟手。
5. 调低灵敏度：同样的格数初速更小、滑得更短。
6. 换触控板滚动：应完全保持原生手感，没有额外惯性。
7. 菜单关掉「启用 Wheel Inertia」：再拨轮应立即恢复一格一格，App 不再拦截任何事件。

### B. 侧键 2D 平移

1. 打开一个可横向/纵向滚动的区域（Safari 宽网页/长网页、Preview PDF、Finder 列表或图标视图）。
2. 按住鼠标「后退」侧键不放，先向右/左移动，再向上/下移动。
3. 期望：水平与垂直都能滚动；自然滚动开启时方向跟手（向右拖=内容右移/视口左滚，向上拖=内容上移/视口下滚）；松手后两轴各自按指数减速，哪轴有速度滑哪轴。
4. 在系统设置里切换「自然滚动」，重按后退键再试：两轴方向应自动反过来。
5. 打开菜单「平移方向反转」：两轴方向同时反过来；再关掉恢复。
6. 快速短按后退键（不移动）：浏览器应照旧后退。
7. 按住后退键 + 移动 1 秒再松开：不应触发浏览器后退。
8. 按「前进」侧键：行为完全不变。

若完全没有反应：先确认菜单第一行是 `✅ 辅助功能已授权`；再用 `--debug-buttons` 确认后退键号；最后检查是否被 Mos 等工具占用。

## 已知坑

- **标准 0.998 是 iOS 式长尾**：默认一格约 2.3 秒。如果觉得太飘，切「快速」或降低灵敏度；这不是 bug。
- **重放的后退点击在部分 App/驱动上可能不生效**：安全输入、远程桌面、某些游戏/Electron App 会过滤合成鼠标事件。按住期间浏览器也不会提前后退，必须等松手。
- **短按判定靠 3 点 / 250 ms**：手抖超过 3 点会被当成平移，长按超过 250 ms 则不会再触发后退。
- **某些 App 不认合成 momentum/scroll 事件**：Electron/游戏/远程桌面/部分 Java 应用可能忽略合成滚动或表现异常。
- **与 Mos / SmoothScroll / Mac Mouse Fix 冲突**：都会改写滚轮/侧键事件，必须只留一个。
- **ad-hoc 签名 + TCC**：每次重新构建 `Wheel Inertia.app` 的代码签名都会变，辅助功能授权可能失效；到系统设置里删掉旧条目再重新添加。
- **安全输入 / 全屏独占应用**：事件 tap 可能收不到事件；此时不会拦截也不会合成。
- **远程控制 / 虚拟机**：注入的滚轮事件可能被视为连续或非连续，取决于宿主。
- **鼠标移动事件开销**：启用后 tap 的 mask 包含 `mouseMoved`（侧键平移需要），普通移动会被逐事件检查后原样放行。
- **键号配错**：如果把自己的「前进」键号填成后退键，前进键就会按后退逻辑处理；改回正确键号即可。
- **升级后旧手感参数不生效**：旧版 `speedMultiplier` / `decay` 已弃用；`panReverse` 也改成了新的 `panDirectionInvert`（默认关），方向改由自然滚动决定。
- **自然滚动是全局设置**：切换系统「自然滚动」后，下一次按后退键生效，不需要重启 App。
- **两轴灵敏度共用**：侧键灵敏度同时作用于上下和左右，没有额外垂直系数。

## 明确不做

每应用规则、滚轮反向、平滑普通滚动（不拖尾时保持系统原样）、滚到底循环、手势录制、快捷键。

## License

MIT，见 [LICENSE](LICENSE)。
