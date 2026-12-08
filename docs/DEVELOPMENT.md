# Glide 开发文档

面向贡献者与维护者的实现、构建和诊断说明。使用者请看 [README](../README.md)。

- **仅 macOS**：CGEvent + Accessibility + NSStatusItem；其他平台需另实现。
- macOS 13+ / arm64，Swift + AppKit，菜单栏常驻（`LSUIElement`，无 Dock 图标）。
- **普通鼠标滚轮完全不处理**：不拦截、不合成、不加惯性，原样交给系统。
- MIT，见 [LICENSE](../LICENSE)。

## 构建与运行

```sh
./build.sh
open "Glide.app"
```

产物：`Glide.app`（ad-hoc 签名）+ `.build/GlideSelfTest`。
`Sources/Tools/` 只编译进测试二进制，发布 `.app` 不含 CLI/harness 符号。

```sh
plutil -lint Info.plist
codesign -dv "Glide.app"
./.build/GlideSelfTest --self-test
./.build/GlideSelfTest --pan-harness
```

`--self-test` 只跑纯逻辑（平移状态机、目标策略矩阵、主导轴锁定、两轴惯性、惯性窗口绑定、触发键捕获/复制粘贴、完整 ⌘ 组合键、日志、appKey 缓存、Settings 迁移、滚轮零处理），不创建窗口，不需要辅助功能权限。

`--pan-harness` 用透明测试窗口里的 `NSScrollView`，把 `PanMachine` 产生的真实水平/垂直事件直接投进去，对「不在末端 / 已到 maxX」做对比，并把光标 warp 到屏幕右缘构造 location 固定、raw delta 非零的拖动；还对比“自由 vs horizontalOnly”的水平带抖动 y 漂移；同样不需要辅助功能权限。

## 源码目录

```text
Sources/App/      AppDelegate 生命周期/组装 + 生产入口
Sources/Core/     Physics / PanMachine / Settings / SettingsStore / 日志缓冲
Sources/Input/    EventTap / SyntheticEvents / DebugLog
Sources/Probe/    ScrollProbe / AppKeyCache / Prewarm
Sources/Actions/  CopyPaste / TriggerCapture / TriggerBinding
Sources/UI/       MenuBar / CaptureWindow / StatusItem
Sources/Tools/    CLI / PanHarness / SelfTest（不进入 .app）
```

## 自检与复现台

### `--self-test`

```sh
./.build/GlideSelfTest --self-test
```

纯逻辑自检，不创建窗口、不需要辅助功能权限。

### `--pan-harness`

```sh
./.build/GlideSelfTest --pan-harness
```

输出 `NSScrollView` 的 `contentView.bounds.origin.x`：不在末端时右/左拖都移动；滚到 `maxX`（3700）后继续往右，`origin.x` 会越界（橡皮筋），往左则离开末端。每个用例使用独立的透明窗口，不读辅助功能权限。

还会把光标 warp 到屏幕右缘，构造 `location=1919, raw delta=8` 的连续拖动：旧的纯位置差路径 0 动作，raw 路径 6 帧累计 48，`NSScrollView` 首帧 1000→1008；用来防止「边缘位置不动 → dx=0」回归。

同一复现台做水平拖动带 5 pt 竖向抖动：自由档 `bounds.origin.y` 从 50 漂到 45，`horizontalOnly` 探测后保持 50；用来防止次轴漂移回归。

### `--probe`（AX 目标探测）

```sh
./.build/GlideSelfTest --probe
./.build/GlideSelfTest --probe --at 600,400
```

输出光标下元素链、`kAXHorizontalScrollBarAttribute` / `kAXVerticalScrollBarAttribute`、`AXScrollBar` 的 orientation、最终 `horizontalOnly / verticalOnly / both / none / rangeUnknown`、耗时和缓存命中。没有 scrollbar 但有 `AXScrollArea` 时记为 `rangeUnknown`，链上会标 `rangeUnknown=yes`。需要辅助功能授权；探测在后台队列，主事件 tap 不等待 AX。诊断日志会打印缓存/默认判定耗时、首个 action 耗时和 probe 完成耗时。

## 诊断日志

### 平移日志（默认关闭）

只有 `--debug-pan` 才开启；默认 `DebugPan.log` 先判开关，不构造字符串、不写盘。开启后内存环形缓冲 4096 行，专用串行队列每 250ms 批量写 `/tmp/glide-debug-pan.log`，文件上限 5MB，超出截断。

```sh
pkill -f 'Glide.app/Contents/MacOS/Glide'
open "Glide.app" --args --debug-pan
tail -f /tmp/glide-debug-pan.log
```

- 首行打印 `ax=` / `post=` / `natural=` / `axisLock=` / `speed=` / 触发键；确认 `ax=true` 且 `post=true`（ad-hoc 重建后授权可能失效）。
- 默认只记语义事件：tap 重建、probe 结果、copy/paste 触发、动量异常、配置变更；不记每帧 emit、不记每次 mouse move。
- 缩放日志单独用 `--debug-zoom` 开启，写 `/tmp/glide-debug-zoom.log`；只记 zoom begin/end 与模式切换。
- 每个滑动手势只保留低频率的 probe/axis 摘要，不再打印 `emit wheelGrid` / `grid tick`。

## 菜单与设置

```
● 启用
  辅助功能授权（未授权，点此请求…）   ← 仅未授权时出现
  滚动速度 ▸  ●1.0× / 0.7× / 1.5×
  复制粘贴 ▸  ●开 / 关
  缩放 ▸  ●捏合 / ⌘+滚轮 / 步长 ▸ 细 3% · 标准 5%(●) / 快 10%
  触发键：鼠标右键 ▸
      鼠标右键        ●（默认）
      鼠标中键
      鼠标后退键
      鼠标前进键
      自定义…
────────
  恢复默认 / 退出 Glide
```

- 「滚动速度」同时缩放拖动位移与松手动量；档位 1.0× / 0.7× / 1.5×，旧值吸附到最近档（2.0→1.5，0.5→0.7）。
- 轴锁定固定为「按目标」：AX 探测的 horizontalOnly/verticalOnly/both/none/rangeUnknown 逻辑保留，用户不可改。
- 「触发键」前四项固定为鼠标右键/中键/后退/前进；「自定义…」打开捕获窗口，支持鼠标 0..31 与键盘 keyCode+修饰键（含纯修饰键）。
- 「复制粘贴」默认开：按住左键轻点右键复制、按住右键轻点左键粘贴；中键完全交还应用。
- 「缩放」默认捏合：按住右键滚轮 → 私有捏合手势；切到「⌘+滚轮」为公开 API 退路。
- 手感参数写死：`rate=0.998/ms`、停止阈值 `0.005pt/ms`、动量封顶 `8000pt/s`、拖动每轴每 tick 48pt、积压上限 96pt，不再暴露菜单。
- 设置保存在 `UserDefaults` 域 `local.glide`。首次启动若新域无配置，会从旧域 `local.wheel-inertia` 只读迁移一次并置 `migratedFromWheelInertia=true`；旧域保留，不删除。

### 权限检测

1. 首次启动若未授权，App 调 `AXIsProcessTrustedWithOptions(prompt: true)` 弹一次系统授权框（每次启动最多一次）。
2. 菜单在未授权时显示「辅助功能授权（未授权，点此请求…）」；点击会再次请求并打开 **系统设置 › 隐私与安全性 › 辅助功能**。
3. App 每 2 秒检查一次权限，并在 App 激活时刷新；授权后自动创建事件 tap、隐藏授权项，撤销后自动降级，不重启 App。

## 触发键与组合键实现

### 触发键

默认是**鼠标右键**（buttonNumber 1）。旧 `triggerButtonNumber` / `panButtonNumber` 直接沿用，0左/1右/2中/3后退/4前进 保持不变。

顶层「触发键：<当前名字> ▸」子菜单固定五项：

```
鼠标右键        ●（默认）
鼠标中键
鼠标后退键
鼠标前进键
自定义…
```

- 前四项点击即绑定，不再枚举设备。
- 「自定义…」打开交互窗口，显示 `请按下任意鼠标键或键盘键…` 和副标题 `按键实时显示在下方的捕获结果里`；捕获后显示 `已捕获：鼠标后退键` / `已捕获：⌥F13`，下方 `确定 (Enter)` / `取消 (Esc)`。
- Enter 在已有捕获时确认，未捕获时无效；Esc 始终取消且不写配置。
- 捕获窗口内不把输入泄漏给其他 App；窗口按钮本身可点击。
- 正常操作中左键事件永不拦截；平移激活期间任何 `*Dragged` 或 `mouseMoved` 都作为位移来源。
- 短按不动（<3pt / <250ms）会重放原始鼠标点击或键盘按键；右键重放为 rightMouseDown/Up，正常弹出右键菜单。
- 鼠标命名：鼠标左键 / 鼠标右键 / 鼠标中键 / 鼠标后退键 / 鼠标前进键 / 鼠标自定义键。
- 键盘命名：F1–F20、Space、Return、Tab、Escape、Home、End、Page Up、Page Down、↑↓←→、A–Z、0–9；修饰键前缀 `⌃⌥⇧⌘`（如 `⌥Space`、`⇧F13`）；纯修饰键显示 `⌃⌥⇧⌘`/`Caps Lock`/`Fn`。
- 持久化：`triggerKind` + `triggerButtonNumber` / `triggerKeyCode` + `triggerModifiers`。
- 左键不参与平移触发；自定义窗口捕获左键也不会改变正常左键行为。
- 触发键范围：鼠标 0–31、键盘任意 keyCode；纯修饰键也可绑定。
- 键盘触发会吞掉绑定键：短按会重放，长按+移动期间自动重复被丢弃。

### 复制粘贴

默认开启。菜单「复制粘贴 ▸ 开 / 关」，没有其他开关。

- **复制：按住左键 + 轻点右键**。右键按下后 <250ms 且累计位移 <4pt 时发完整 `⌘C`，并吞掉这次右键 up，避免弹出右键菜单。左键 down/up/drag 始终原样放行。
- 复制后**选区保持原样**：不发 `←`、不合成单击、不折叠选区，也不发 `⌘C` 之外的任何按键。
- **粘贴：按住右键 + 轻点左键**。右键按下后累计位移 ≤3pt 时左键 down 触发完整 `⌘V`，吞掉这次左键 down/up 与右键 up，不产生点击副作用。
- 按住右键先拖动（累计 >3pt）再点左键 → 判为平移，左键事件零副作用。
- 发 `⌘C` 前先用 AX 读焦点元素的 `AXSelectedText`：空串或全空白 → 直接跳过，不发键、不触觉、不弹徽标；AX 不支持/报错按未知处理，继续正常复制。
- 成功判定用 `NSPasteboard.changeCount` 前后比对：变化 → 光标旁绿色 ✓ 徽标（22pt，0.06s 淡入 / 0.35s 停留 / 0.2s 淡出）+ 一次 `NSHapticFeedbackManager` 轻触觉（`.alignment`，macOS 没有公开的 light pattern）；未变 → 完全静默，无徽标、无触觉、不补发按键。
- 合成是一个完整四步序列：Command `flagsChanged` 按下 → C/V `keyDown` → C/V `keyUp` → Command `flagsChanged` 抬起。只给字母键带 flag 在 Terminal 等应用不稳定；序列全部带自识别标记，Glide 的 tap 跳过。
- **中键不再参与复制粘贴**，完全交还应用；即使设为平移触发键，也只按平移规则工作。
- 复制/粘贴不影响右键/后退/前进平移；普通左键单击/双击/拖选/拖放零拦截。

### 缩放（右键 + 滚轮）

- 按住**右键**（固定 buttonNumber 1，与平移触发键解耦）滚动滚轮：向上放大、向下缩小。
- 一格 = 当前步长（默认 0.05；可选 3% / 5% / 10%）；一格分摊到多帧，每 8ms 按 0.35 指数逼近，单帧封顶 = 3 × 步长；停止 100ms 后发 ended。
- 非连续鼠标滚轮每个事件算 1 格；连续/高分辨率事件按 `points / 60` 折算格数。
- 菜单「缩放 ▸ 捏合 / ⌘+滚轮 / 步长 ▸ 细 3% / 标准 5% / 快 10%」，默认捏合 + 标准 5%。
  - **捏合**：`NSEventTypeGesture`(29) 私有事件；Figma/Preview/地图等画布应用通常识别。
  - **⌘+滚轮**：复用无相位连续滚动并加 Command 修饰，适合不认私有捏合的 App；浏览器里可能表现为页面缩放。
- 只在右键按住时吞滚轮；未按右键时普通滚轮完全原样放行。
- 私有捏合可能在 macOS 升级后失效；失效时切 ⌘+滚轮，不影响平移/复制粘贴。

## 实现与物理参数

### 2D 平移与方向

- 按住平移按键 + 上下/左右拖动：水平与垂直各生成连续滚动事件。
- 平移期间用 `kCGMouseEventDeltaX/Y` 的 raw delta 累计，不再只靠光标 `location` 差值；光标贴屏幕边缘、位置被钳住时仍能继续滚。
- 方向读全局 `com.apple.swipescrolldirection`（1 = 自然；缺键按自然=1）：
  - 自然滚动：向上拖 = 触控板双指上推同方向，向右拖 = 内容跟着手走（视口向左滚）。
  - 关闭自然滚动：两轴自动反过来。
- 每次按下平移按键时会重新读取自然滚动设置；在系统设置里切换后，下一次按住即生效。
- **轴策略固定为按目标**：按下触发键时后台 AX 探测光标下目标的滚动条方向：
  - `horizontalOnly`：强制只发 axis2；竖向抖/斜移忽略。
  - `verticalOnly`：强制只发 axis1。
  - `both` / 探测失败 / 超时：走主导轴逻辑——累计 6 pt 后锁主轴，锁定前不发；次轴一律 0；每个事件次轴 >1.5×主轴且连续 3 个事件才切换。
  - `none`（无滚动条、无限画布、自绘滚动）：自由两轴都发，不限制斜移。
  - `rangeUnknown`（有 AXScrollArea 但 AX 没有 scrollbar/range，Orca/Electron 常见）：按自由两轴处理。
  - **发送只有一条路径**：`continuous=1`、不写 scroll/momentum phase 字段、8ms、像素 point + fixed；只有无相位一条发送路径。
  - 拖动阶段由固定 **8ms** timer 排空，每轴每 tick 最多 **48pt**（约 6000pt/s）；积压上限 **96pt（2 帧）**，超出按比例丢弃并记 `pan clamp dropped=N`。单帧不拆分，27pt 输入一帧发完；一次性 100pt 大跳按 48 + 48 + 4 三帧守恒。
  - **松手后动量不走队列、不受 48pt/tick 限制**：每 8ms 直接发 `v × dt`（亚像素交给 fixed），v 单调衰减；松手时把未发完的拖动积压折算进初速（`v0 = 拖动速度 + backlog/8ms`），初速固定封顶 8000pt/s。
  - **惯性绑定松手时的窗口**：`CGWindowListCopyWindowInfo` 捕获鼠标下最前面的 layer 0 窗口，记录 windowID / owner pid / frame / anchor；拖动阶段仍按鼠标位置投递，只有动量帧定向到绑定窗口（event location=anchor，目标 pid + 私有字段 51/58，`postToPid`）。鼠标移到别的窗口不会改变投递目标。
  - 绑定窗口每 100ms 探活一次（单 windowID 查询，检查 owner pid 与 `kCGWindowIsOnscreen`）；关闭、最小化、隐藏或切空间 → 立即停止并丢弃剩余惯性，绝不回退 cghid。到滚动边界时事件仍只落在原窗口，系统忽略，不会转投其他窗口。
  - 非自由模式**一帧只发一个轴**；锁定轴的次轴位移直接丢弃不 flush；`none`/`rangeUnknown` 才双轴同帧，并各自限速。切轴日志：`axis switch horizontal→vertical reason=...`。
  - 亚像素用 fixed 承载：每帧 `points` 可不足 1 点，`point` 取整、`fixed = points*65536/10`（16.16 定点）；只有 point 与 fixed 都为 0 时才跳过。
  - 三个 delta 字段按 OpenLogi 写序写满：整数行 → fixed-point → point，point 最后写保证像素精度；拖动阶段用 `.cghidEventTap` + `CGEventSource(stateID: .hidSystemState)`，动量阶段按绑定窗口 `postToPid`。
  - 惯性阈值 5 pt/s；跨阈值前那帧即使 <1 点也发完再停，之后不再发；松手后每帧距离强制非递增。
  - 自由模式加次轴死区：`|minor| < 20% × |major|` 时次轴发 0；真 45° 斜拖两轴都发。
  - 平移开始先用**同一 App（pid + bundle id）的缓存**立即定轴策略（TTL 45s，最多 16 个 App，LRU 淘汰；只存三态/时间戳/appKey，不留元素链）；没有缓存则先按自由两轴立即发，AX 探测在后台，结果只影响后续帧。
  - 预热只在两种时机发起：App 激活后 200ms、指针在某 App 内静止 ≥300ms；同 App 1s 节流、失败/超时 2 次/30s、pan active 时跳过；缓存命中或启动时不再额外探测。

### 物理模型（只作用于平移）

- 发送只有一条路径：`continuous=1`、不写 scroll/momentum phase 字段，8ms 一帧；不再发送任何手势相位。
- 拖动阶段：每轴每 tick 最多 48pt、积压上限 96pt，余量结转；亚像素用 `fixed=points*65536/10`，`point` 取整。
- 松手时每个轴各自启动 `InertiaEngine`：
  - 速度单位 **pt/ms**；指数衰减 `v ← v × rate^dt`，位移 `Δ = v × (rate^dt − 1) / ln(rate)`。
  - 固定 `rate=0.998/ms`、停止阈值 `0.005 pt/ms`、封顶 `8 pt/ms`。
  - 初速 = 释放速度 + 未发完 backlog / 8ms，再封顶；动量阶段直接发 `v×dt`，不走拖动队列。
  - 两轴独立；按目标锁定只启动锁定轴；none/rangeUnknown 两轴都启动，但次轴小于主轴 20% 时归零。
- 定时器固定 8ms；物理用真实 `CACurrentMediaTime` dt，松手后每帧距离强制非递增。

参考（固定 0.998/ms，到 0.005 pt/ms 停止）：

| v0 | 总滑行 | 时长 |
| --- | --- | --- |
| 2.000 pt/ms | 996.5 pt | 2.99 s |

## 人工验收清单

**先退出 Mos / SmoothScroll / Mac Mouse Fix 等会改写鼠标事件的工具。**

1. 打开一个可横向/纵向滚动的区域（Safari 宽网页/长网页、Preview PDF、Finder）。
2. 菜单「触发键」选固定右键/中键/后退/前进，或用「自定义…」捕获一个键。
3. 按住该键，向上/下/左/右拖动：
   - 自然滚动开启时方向跟手（向上拖=内容上移/视口下滚；向右拖=内容右移/视口左滚）；
   - 松手后：按目标锁定只沿当前主轴指数减速；none/rangeUnknown 两轴各自减速。
4. 在系统设置切换「自然滚动」，再按住拖动：方向应自动反过来。
5. 在只有横滚/只有竖滚/两者都有的窗口分别拖动；无限画布应能斜拖。轴策略固定为按目标，无菜单可切。
6. 快速短按（不移动）：鼠标触发键重放点击，键盘触发键重放按键。
7. 按其他鼠标/键盘输入：完全不受影响，也不会触发平移。
8. 菜单关掉「启用」：所有鼠标/键盘事件恢复原生行为，App 不再拦截。
9. 多窗口惯性：在窗口 A 快速拖动并松手，立即把鼠标移进窗口 B：
   - B 完全不动；A 继续原来的惯性直到自然减速或到达边界；
   - 惯性中关闭 A：剩余滚动立即停止，B 仍不动。
10. Terminal 复制/粘贴：选中终端文字 → 左键按住 + 右键轻点，剪贴板更新且有一次轻触觉；右键按住 + 左键轻点粘贴生效。空选区/复制失败不应有触觉或徽标。

## 实现侧已知限制

- **自定义窗口会吞掉捕获输入**：窗口打开期间窗口外的第一个鼠标/键盘输入不会触发它原本的动作；Enter/Esc 固定用于确认/取消，不参与绑定。
- **空选区/复制失败静默**：AX 预检为空时不发 `⌘C`；`changeCount` 未变时也不弹徽标、不给触觉。
- **粘贴组合键**：右键按住后累计位移 >3pt 即按平移处理，不再粘贴；左键 down/up 会被吞掉。
- **滚动边界不可通用探测**：惯性绑定窗口到边界后，后续动量事件仍只投递给原窗口并被系统忽略，不会转移；Glide 不读取各 App 的 AX 滚动条位置来提前取消发动机。
- **中键**：不再被 Glide 拦截，原生自动滚动等行为恢复；把它设为平移触发键时才按平移规则处理。
- **合成无相位 continuous 事件并非所有 App 都认**：Electron/游戏/远程桌面/部分 Java 应用可能表现异常；这是目标 App 的事件处理差异。
- **短按判定靠 3 点 / 250 ms**：手抖超过 3 点会被当成平移，长按超过 250 ms 则不会再触发点击重放。
- **ad-hoc 签名 + TCC**：每次重新构建 `Glide.app` 的代码签名都会变，辅助功能授权可能失效；到系统设置里删掉旧条目再重新添加。
- **安全输入 / 全屏独占应用**：事件 tap 可能收不到事件；此时不会拦截也不会合成。
- **HID 无相位 wheel 与 Accessibility Zoom**：本工具不接管系统辅助功能 Zoom；若系统开启该缩放，按住其修饰键滚轮仍走系统原逻辑。

## 分发备注

- 分发为 **arm64-only、macOS 13+**；Intel 机器不能运行。
- 未公证：Homebrew 7 已移除 `--no-quarantine`，装完要清一次 quarantine（或首次用「仍要打开」）。
- 当前 bundle id `local.glide` 仅作本地分发；对外发布前应改成反域名。改 bundle id 等于新 App，辅助功能授权和设置都要重来。
- 发布产物：`./dist.sh` 生成 `dist/Glide-<version>.zip`、`.dmg`、`sha256.txt`，并回填 `homebrew-glide/Casks/glide-scroll.rb`。

## 明确不做

滚轮平滑/惯性、每应用规则、滚轮反向、滚到底循环、手势录制、快捷键。
