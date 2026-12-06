# Glide 性能分析（issue #3）

日期：2026-12-06
范围：只读分析，不改源码、测试、README、Cask、版本号。
工作副本：`/Users/pp/orca/workspaces/wheel-inertia/wheel-inertia`，基线 `286ae4a`（1.2 / build 3）。
本机：macOS 26.6.2 (25G83)，Apple M4。

## 结论先行

1. 当前没有发现明显的内存泄漏或 O(n²) 热点。运行中的 Glide 1.2(3) 物理足迹 **18.8–19.3 MB**（峰值 20.3 MB），malloc 合计 **35,810 节点 / 5.97 MB**；与 32ea8bc 的 17.0 MB 基线同一量级。
2. 最值得做的两项都有实测数据：**平移起手时在主线程枚举全部窗口（0.22–0.30 ms/次）**，以及**指针每个移动/拖动都新建并销毁一个 `Timer`（2.17 µs/次）**。两者都在事件 tap 回调路径上。
3. 最大的“未测量但风险高”项是 **tap mask 常驻包含全部键盘事件** 和 **`probeSync` 没有总时限**；前者让每次敲键都同步经过 Glide 主线程，后者理论上可让 AX 队列被一个卡死的目标 App 拖住数十秒。
4. 唯一会改变滚动事件形态的建议是“自由模式双轴合并为一个滚轮事件”，必须人工验收手感；其余建议均可保持行为不变。

---

## 1. 基线

### 1.1 历史基线

- `32ea8bc perf: 收敛事件监听、预热与探测缓存足迹`：鼠标触发时从 tap mask 去掉 `mouseMoved`；预热收敛为 App 激活 200 ms 与指针静止 300 ms 防抖；`ProbeCache` 限 16 条 LRU、记录只存 appKey/三态/时间戳；元素链仅 debug 构造；`CursorBadge` 隐藏后清空内容并复用窗口。
- 该提交说明的足迹为 **21.6 → 17.0 MB**（取自 issue 背景，提交正文未重复数字）。下文所有对比把 17.0 MB 当作**物理足迹（physical footprint）**，不是 RSS。

### 1.2 当前运行态（只读采样）

采样对象：本机正在使用的 `/Applications/Glide.app`，pid 40694，1.2 (3)，采样时已运行约 45 分钟。命令：

```sh
ps -o pid,rss,vsz,pcpu,pmem,etime,thcount -p 40694
vmmap -summary 40694
footprint -p 40694
heap -s 40694
defaults read local.glide          # 只读当前配置
```

结果：

| 指标 | 数值 | 说明 |
|---|---|---|
| 物理足迹 | 18.8 MB（15:37:42），峰值 20.3 MB | `vmmap -summary` |
| 物理足迹 | 19 MB；`MALLOC_SMALL` dirty 13 MB | `footprint -p` |
| RSS | 62,496–62,560 KB（约 61 MiB） | `ps`；含共享库常驻页，不能与 17 MB 基线直接比较 |
| VSZ | 435,659,392 KB | dyld 共享缓存保留地址，无实际意义 |
| CPU | 0.5% | `ps` 衰减平均，空闲态 |
| malloc | 35,810 节点 / 5,965,360 字节 | `heap -s` |
| 常驻配置 | 触发=鼠标右键(1)，复制粘贴=开，缩放=⌘+滚轮，步长 0.05 | `defaults` 中 `settings.v1` 解码 |

当前 malloc 里有两个 81,920 字节的 `_ContiguousArrayStorage<Optional<String>>`：就是 `DebugPan` 与 `DebugZoom` 各一个 4096 槽日志环形缓冲（关闭日志时也分配），见 P-07。

### 1.3 微基准（独立进程，`swiftc -O`）

在同一台机器、同一时段用独立 CLI 进程测的“单次操作成本”。数字用于比较量级，不代表 App 内完整路径；源码见附录 A。

| 操作 | 单次成本 | 备注 |
|---|---:|---|
| `Timer(timeInterval:0.3,repeats:false,block)` + `tolerance` + `RunLoop.main.add` + `invalidate` | **2.169 µs** | 与 `notePointerActivity` 完全同构 |
| `CGWindowListCopyWindowInfo` 全量列表 | **218.97 µs** | 当前 23 个屏幕窗口 |
| `ScrollProbe.appKey(at:)`（列表 + 命中测试 + `NSRunningApplication` + 字符串） | **303.57 µs** | 平移起手调用的完整路径 |
| `AXIsProcessTrusted()` | 0.356 µs | 权限轮询每秒一次的成本可忽略 |
| `CFPreferencesCopyValue`（自然滚动） | 0.459 µs | 每次触发键按下读一次 |
| `PanMachine.mouseMoved`（主导轴，80 ms 采样窗） | 0.124 µs | 含 Action 数组构造 |
| `PanMachine.mouseMoved`（自由模式） | 0.068 µs | |
| 80 元素 tuple 数组 `append` + `removeFirst` | 0.032 µs | 速度采样窗维护 |
| `CGEventSource(stateID:)` 新建 | 0.851 µs | 缩放每帧新建一次 |
| `CGEvent(scrollWheelEvent2Source:)` 新建 | 0.168 µs | |
| `getIntegerValueField` ×2 | 0.011 µs | |
| `event.timestamp` / `CACurrentMediaTime()` | 0.002 / 0.014 µs | |
| `String(format:)` 5 字段 | 2.625 µs | 仅 `--debug-pan` 开启时执行 |

---

## 2. 发现总表（按预期收益排序）

“收益”优先用实测值；无法测量的写“未测量”并给出方法。“风险”指改动的回归风险，不是收益风险。

| # | 现象 | 证据（file:line） | 预期收益 | 风险 | 影响手感 | 验证方式 |
|---|---|---|---|---|---|---|
| P-01 | 每次平移起手在主线程枚举全部窗口，只为查 appKey 缓存 | `AppDelegate.swift:982-984`；`ScrollProbe.swift:166-172,116-137` | 实测 0.22–0.30 ms/次起手；窗口越多越慢 | 低（复用已有 `AppKeyCache` 或短期缓存） | 是（起手延迟） | 微基准 + `--debug-pan` elapsed + 人工 |
| P-02 | 指针每个 move/drag 都 `invalidate` 旧 `Timer` 再新建一个 | `AppDelegate.swift:323-343,1412-1414` | 实测 2.17 µs/事件；125 Hz 约 0.027% CPU，1000 Hz 约 0.22% CPU，且每次堆分配 NSTimer+block | 低 | 否 | 预热度测试 + 计数器 + 人工确认预热仍触发 |
| P-03 | tap mask 常驻包含 `keyDown/keyUp/flagsChanged`；键盘触发模式还常驻全部 `mouseMoved` | `TapEvents.swift:10-20`；`AppDelegate.swift:867,939-948,1197-1200` | 未测量；每次敲键/移动鼠标都同步进 Glide 主线程，减少回调数量 | 中（捕获窗口需临时扩 mask） | 是（键盘输入延迟） | 回调计数器 + Instruments + 人工打字 |
| P-04 | `probeSync` 无总时限；调用方重复算 appKey；无同 App 单飞；pan 中仍继续 AX | `ScrollProbe.swift:85,179-200,222-296,267-279,305-346`；`AppDelegate.swift:346-352,377-387,984-996` | 未测量；代码上限约 60 s/次探测，串行 prewarm 队列可被拖住 | 中（探测质量/返回时机） | 间接（轴策略、目标 App 卡顿） | 注入慢 AX + 日志 duration/deadline + 人工 |
| P-05 | 复制路径在 tap 回调内同步做 AX 选区预检，最坏 2×10 ms | `CopyPaste.swift:105-106,127-143`；`AppDelegate.swift:1469-1475`；`SelectionProbe.swift:10-11,25-47` | 未测量；最坏 20 ms 全局输入停顿/次复制 | 中（异步化改变返回时机） | 是（复制瞬间全局输入） | 日志计时 + 人工在慢 App 复制 |
| P-06 | 自由模式每 8 ms 对两个轴各发一个合成滚轮事件 | `AppDelegate.swift:1641-1646,1671-1676,1701-1713`；`SyntheticEvents.swift:20-52` | 自由模式下合成事件最多 250 个/秒 → 合并后 125 个/秒 | 中（双轴事件被目标 App 解释的方式可能不同） | 是（Electron/Orca 等自由模式） | SelfTest 字段 + 发送计数 + 人工 |
| P-07 | 即使日志关闭，仍有两个 4096 槽环形缓冲 | `Logging.swift:19-30`；`DebugLog.swift:6`；`ZoomLog.swift:11,30-32` | 实测堆中 2 × 81,920 B = 160 KiB 常驻 | 极低 | 否 | `heap -s` 前后对比 |
| P-08 | 权限轮询每 2 s 一次且永不停止 | `AppDelegate.swift:737-744,792-824` | 约 43,200 次唤醒/天；CPU 实测可忽略（0.356 µs/次） | 低（撤销权限的发现时机） | 否 | 计时器计数/`powermetrics` |
| P-09 | `AppKeyCache` 网格条目无上限、无主动清理；`PrewarmPolicy.attempts` 条目也不删除 | `AppKeyCache.swift:17,28-43`；`Prewarm.swift:4-25` | 未测量；按屏幕面积估算上限数百 KB | 低 | 否 | 遍历屏幕后 `heap -s` 对比 |
| P-10 | `PanMachine` 每 move/up 构造 Action 数组，生产路径直接丢弃 | `AppDelegate.swift:1266-1278,1493-1497`；`PanMachine.swift:108-148` | 实测 0.124 µs/事件（1000 Hz 约 0.012% CPU） | 中（状态机重构） | 否（若状态不变） | 微基准 + 全量自测 |
| P-11 | 菜单打开时 `rebuildPanButtonMenu` 被调用两次 | `AppDelegate.swift:509-519,568-571,573-595` | 未测量；每次重建 5 个 `NSMenuItem`+1 个 `Set` | 极低 | 否（外观需看） | 菜单截图 + 调用计数 |
| P-12 | 构建未开 `-whole-module-optimization` | `build.sh:28-36` | 实测二进制 564,760 → 440,344 B（−22.0%），`__TEXT` −13.3%；运行时未测量 | 低 | 否 | 二进制大小 + 启动/足迹测量 |

---

## 3. 逐项证据

### P-01 平移起手在主线程枚举全部窗口

路径：`beginPanSession` → `ScrollProbe.cachedResult(at:)` → `ScrollProbe.appKey(at:)` → `CGWindowListCopyWindowInfo`。

- `Sources/App/AppDelegate.swift:982-984`：`axisLock == .target` 时，起手第一步就同步查缓存。
- `Sources/Probe/ScrollProbe.swift:166-172`：`cachedResult(at:)` 先算 `appKey(at:)`。
- `Sources/Probe/ScrollProbe.swift:116-137`：`appKey` 每次调用 `CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], ...)`，再遍历字典、构造 `NSRunningApplication` 和 `"pid:bundle"` 字符串。
- `Sources/Probe/AppKeyCache.swift:3` 明确写着“只给 probe/预热路径，不进手势关键路径”——平移起手没有用它。

成本：微基准在 23 个屏幕窗口下测得窗口列表 **218.97 µs**，完整 `appKey` **303.57 µs**。这段在事件 tap 回调的主线程执行，直接落在“按下触发键 → 第一帧滚动”的路径上；窗口数量线性增长。

预期收益：默认配置下每次平移起手省 0.2–0.3 ms；窗口多、多显示器时更明显。

风险：如果直接把 `AppKeyCache` 用在起手路径，1 s TTL 内跨 App 快速移动鼠标可能命中错误 App 的探测结果，导致起始轴策略短暂错误。建议用更短 TTL（如 250 ms）或按“点所在窗口”失效，而不是无条件复用 1 s 缓存。

验证：改动后看 `--debug-pan` 中 `probe cache hit ... elapsed=%.1fms` 的 elapsed 是否降到微秒级；用 Instruments Time Profiler 确认 tap 回调内不再出现 `CGWindowListCopyWindowInfo`；人工在 Finder/Figma 验证起手无迟滞。

### P-02 每个指针事件新建/销毁 Timer

- `Sources/App/AppDelegate.swift:323-343`：`notePointerActivity` 每次都 `hoverDebounceTimer?.invalidate()`、置 nil，然后新建 `Timer(timeInterval: 0.3, repeats: false)`、设置 tolerance、加入主 RunLoop。
- `Sources/App/AppDelegate.swift:1412-1414`：`handleMouse` 对每个 `mouseMoved` 或任意拖拽事件调用它。
- `Sources/Probe/Prewarm.swift:30-52`：真正的防抖状态只做整数自增和两次时间比较，本身几乎零成本（实测 0.008 µs）。

成本：微基准 **2.169 µs/次**（创建 + tolerance + add + invalidate）。按常见 125 Hz 鼠标，拖拽期间约 0.027% CPU；1000 Hz 游戏鼠标约 0.22% CPU。更重要的是它在 tap 回调里，且每个事件产生一次 `NSTimer` + block 堆分配。键盘触发模式还会把裸 `mouseMoved` 加入 mask，鼠标一动就按设备速率触发（见 P-03）。

预期收益：把每事件分配改成“单个定时器推到未来”或“单个 300 ms 周期定时器检查最后活动时间”，可消除 1000 次/秒级别的分配与 RunLoop 增删。CPU 收益中等偏小，但事件路径更干净。

风险：低。`PrewarmDebounce` 的 generation/fired 语义已有自测覆盖（`Sources/Tools/SelfTest.swift:2279-2281` 一带），需要保证“静止满 300 ms 只触发一次、移动后重新计时”。

验证：保留现有防抖自测；加一个“事件流 1000 次不产生 1000 个 Timer”的测试钩子；`--debug-pan` 确认 `probe prewarm ...` 仍按预期出现。

### P-03 tap mask 过宽

- `Sources/Input/TapEvents.swift:10-15`：`baseMask` 无条件包含 `keyDown`、`keyUp`、`flagsChanged`、左右/其他键的 down/up/dragged 以及 `scrollWheel`。
- `Sources/Input/TapEvents.swift:18-20`：只有 `mouseMoved` 按触发键类型裁剪；`kind == .key` 时加回 `mouseMoved`。
- `Sources/App/AppDelegate.swift:867`：创建 tap 时使用该 mask；`:939-948` 把事件分派给 `handleMouse` / `handleKeyboard`。
- `Sources/App/AppDelegate.swift:1197-1200`：键盘触发为鼠标时，`handleKeyboard` 只做一次 guard 就放行。

成本：未测量。tap 是 `.cgSessionEventTap` + `.headInsertEventTap` + `.defaultTap`（`AppDelegate.swift:863-870`），属于同步主动过滤：mask 内每个事件都要等 Glide 主线程回调返回，事件才继续。当前鼠标触发配置下，每次敲键、每次 modifier 变化都走一次 Glide；键盘触发配置下，每个鼠标移动也走一次，并与 P-02 的 Timer 分配叠加。

预期收益：按 `(triggerKind, copyPasteEnabled, 捕获窗口是否打开)` 计算 mask。鼠标触发且复制粘贴关闭时，可去掉全部键盘事件与左键事件；只在打开自定义触发键捕获窗口时临时扩到全键盘/全鼠标，关闭后恢复。收益是减少全局同步回调数量，降低 Glide 主线程繁忙时拖慢系统输入的概率。

风险：中。捕获窗口需要“按下任意键”都能收到，必须在显示/关闭窗口时重建 tap；触发键在 mouse↔key 切换时已有 `rebuildTapForTriggerKind`（`AppDelegate.swift:845-855`），可以复用。需要覆盖：捕获窗口内所有键可捕获、复制粘贴开/关时左右键组合仍工作、普通滚轮仍被缩放门控看到。

验证：加事件分类回调计数器，比较改前/改后各类事件进入 Glide 的次数；Instruments 看主线程负载；人工在键盘触发模式下打字与移动鼠标确认无卡顿。

### P-04 probeSync 无总时限、重复工作、无单飞

路径成本：

- `Sources/Probe/ScrollProbe.swift:179-200`：`request` 确实有一个 80 ms 的主线程兜底（`timeout = 0.08`，`:85`），但只是向调用方返回 `.both`；后台 `probeSync` **不会被打断**。
- `Sources/Probe/ScrollProbe.swift:222-296`：`probeSync` 从 `AXUIElementCopyElementAtPosition` 开始，向上最多 24 层（`:271`），每层 `inspect` 一个最多 2 层的子树（`:273`），全局 `limit = 240` 个元素（`:267`）。
- `Sources/Probe/ScrollProbe.swift:305-346`：每个元素至少读 role、水平滚动条、垂直滚动条、orientation、children 五次 AX 属性；`:272` 每层设 0.05 s messaging timeout。
- 代码上限：240 个元素 × 约 5 次 AX 调用 × 50 ms ≈ **60 s**（纯上限，实际取决于目标 App；不是实测）。
- `Sources/App/AppDelegate.swift:382`：预热路径直接 `ScrollProbe.probeSync(...)`，没有 `request` 的 80 ms 兜底；`prewarmQueue` 是串行队列（`:94-95`），一个卡死的目标会堵住后续所有预热。
- `Sources/Probe/ScrollProbe.swift:196-198`：pan 起手的探测走 `ax-probe` 队列；手势结束后探测仍在跑，继续对目标 App 发 AX 请求，可能与目标 App 的滚动渲染抢主线程。
- 没有按 appKey 的 in-flight 去重：快速连续起手或反复切换 App，会叠加多个探测。
- 重复窗口枚举：`handleStationaryPrewarm` 已在 `AppDelegate.swift:348` 用 `AppKeyCache` 算出 key，`:382` → `probeSync` 在 `ScrollProbe.swift:251` 又调用 `appKey(at:)` 枚举一次；App 激活预热 `point == nil` 时还会先 `windowCenter`（`:139-156`）枚举一次，共两次全量窗口列表。
- `AppKeyCache` 本身在 `:37` 先解锁再调用 provider，两个线程可同时做同一格窗口枚举（重复工作，不导致错误）。

预期收益：给 `probeSync` 一个基于 `started` 的硬截止（在 while/inspect 中检查），把已知 appKey/point 传进去避免再次枚举，按 appKey 做单飞（同 App 已有探测在跑就复用结果/跳过），pan active 时在探测内部早退。收益主要是**最坏情况可控**，不是日常 CPU。

风险：中。截止太短会降低 `rangeUnknown` 判定质量；单飞需要处理“手势结束后结果仍要写缓存”的语义。保持主线程 80 ms 兜底不变。

验证：用注入的慢 provider/假 AX 测截止；`--debug-pan` 里 `duration`/`error` 落地 deadline 标记；人工在 Electron/Orca 连续起手确认轴策略不跳变。

### P-05 复制路径在 tap 回调内同步做 AX

- `Sources/App/AppDelegate.swift:1469-1475`：`rightMouseUp` 分支直接调用 `copyPaste.handleRightUp`。
- `Sources/Actions/CopyPaste.swift:105-106`：命中复制条件时同步 `performCopy()`。
- `Sources/Actions/CopyPaste.swift:127-133`：`performCopy` 第一步就是 `selectionProbe()`。
- `Sources/Input/SelectionProbe.swift:25-47`：系统级元素取焦点元素，再读 `AXSelectedText`；两个元素各设 10 ms messaging timeout。`:10-11` 注释写明“最坏阻塞 tap 20 ms；超时即按 unknown 继续复制”。

成本：实际值未测量（分析进程没有辅助功能权限，`AXIsProcessTrusted()` 返回 false，无法对真实 App 计时）。20 ms 是按代码配置的上界。

预期收益：把预检放到 `rightMouseUp` 之后异步执行，`performCopy` 继续用 changeCount 判定；点击后 10–20 ms 内不阻塞全局事件流。复制本身已经有异步校验（`:146-165`），可以复用同一套 generation 取消语义。

风险：中。异步化会改变“空选区 → 不发 ⌘C”的返回时机；需要保证在用户下一次手势前完成或取消，且不弹错徽标。手感需人工确认（复制反馈延迟）。

验证：在 `performCopy` 前后加 debug 计时（仅 `--debug-pan`）；人工在大型 App/卡顿 App 中复制，同时快速移动鼠标确认无全局顿挫。

### P-06 自由模式每帧发两个合成滚轮事件

- 自由模式来源：`PanMachine.swift:389-405`，`applyProbe(.none/.rangeUnknown)` 把 `motionStyle` 设为 `.free`（Electron/Orca 常见 `rangeUnknown`），或用户把 `axisLock` 设为 `.free`。
- `Sources/App/AppDelegate.swift:1641-1646`：拖动排空时，水平、垂直各调一次 `postWheelGrid`。
- `Sources/App/AppDelegate.swift:1671-1676`：动量阶段同样每轴各一次 `postGridMomentum`。
- `Sources/Input/SyntheticEvents.swift:20-52`：`makeEvent(axis:)` 只填一个轴，另一个轴写 0；事件本身是 `wheelCount: 2` 的双轮事件。

成本：8 ms tick → 自由模式下最多 2 事件/帧 = **250 个合成事件/秒**（拖动或动量期间）；锁定轴模式是 125 个/秒。合并后可以每帧构造 1 个双轴事件：同时写 axis1/axis2 的 line/fixed/point 字段，保持现有“point 最后写”的顺序。

预期收益：自由模式下合成事件与 `CGEvent` 分配减半（最多 125 个/秒）；对目标 App 是更接近触控板的一次双轴滚动。

风险：中。部分 App 可能把“单事件双轴”和“连续两个单轴事件”解释得不同（尤其带惯性/动画的滚动容器）。必须人工验收，不能只靠自测。

验证：SelfTest 断言行字段与符号；加一个自由模式帧计数断言（每 tick 只发 1 个事件）；人工在 Orca/Electron/Figma 对比拖动与惯性手感。

### P-07 日志关闭时仍预分配两个环形缓冲

- `Sources/Core/Logging.swift:19-30`：`AsyncLog.init` 无条件 `Array(repeating: nil, count: 4096)`。
- `Sources/Input/DebugLog.swift:6`：`DebugPan.shared` 是静态常量，首次访问即初始化。
- `Sources/Input/ZoomLog.swift:11,30-32`：`ZoomLog` 持有 `AsyncLog`，`DebugZoom.shared` 同理。
- 实测：`heap -s 40694` 中 `2 × 81,920 B` 的 `_ContiguousArrayStorage<Optional<String>>`，共 **160 KiB**；默认两个日志都关闭。

预期收益：把 `storage` 延迟到 `enabled == true` 时（或 `start()` 时）再分配，可省 160 KiB 常驻足迹。相对 19 MB 约 0.8%，但零风险。

风险：极低。注意 `enqueue`/`flushLocked` 需要处理“未分配”状态。

验证：改动前后 `heap -s` 对比数组块；`--debug-pan` 下日志仍正常落盘（现有 AsyncLog 自测覆盖 250 ms 批量/环形/5 MB 截断）。

### P-08 权限轮询 2 s 永不停止

- `Sources/App/AppDelegate.swift:737-744`：2 s 重复 `Timer`，tolerance 0.5 s，`.common` 模式。
- `Sources/App/AppDelegate.swift:792-824`：每次 `refreshEnvironment` 只读一次 `AXIsProcessTrusted()`；已授权且 tap 存在时不做其他工作。

成本：`AXIsProcessTrusted()` 实测 0.356 µs，CPU 可忽略；主要是每 2 s 一次空闲唤醒（约 43,200 次/天）。对比：`installTrustObserver` 已经在 App 激活时刷新（`:782-790`），tap 被系统禁用时也有同步重启用路径（`:898-911`）。

预期收益：授权后停掉轮询，或退化为 30 s 一次；空闲功耗略降。

风险：低。撤销辅助功能后，若用户不再切 App，可能延迟感知；但 tap 被禁用会走 `reenableTapAfterSystemDisable`，且菜单打开会刷新状态。需要产品确认“撤销后多快要在菜单栏反映”。

验证：计时器触发计数；`powermetrics --samplers tasks`（需 sudo）看唤醒；人工撤销/授予权限验证菜单栏状态。

### P-09 小缓存没有容量上限

- `Sources/Probe/AppKeyCache.swift:17`：`entries: [GridKey: Entry]` 只增不减；`:28-43` 只在命中同一格时检查 TTL，过期条目不会主动清理。
- `Sources/Probe/Prewarm.swift:4-25`：`attempts: [String: [TimeInterval]]` 每个 App 保留数组；过滤只发生在 `allow` 调用时，空数组也不删除。
- 对照：`ProbeCache` 已在 32ea8bc 改为 16 条 LRU（`ScrollProbe.swift:12-62`），这块没问题。

成本：未测量。按屏幕面积/64² 估算，单块 5120×2880 屏约 3,600 个格，条目百余字节量级，上限数百 KB；`attempts` 的条目数受启动过的 App 数约束。属于“长期运行缓慢增长”，不是当前 19 MB 足迹的主要来源。

预期收益：低。加一个简单的数量上限或“TTL 过期时顺手全表清理”即可。

风险：低。

验证：遍历多屏后 `heap -s` 对比；构造 10k 次不同 point 的自测断言容量上限。

### P-10 PanMachine 构造后丢弃的 Action 数组

- `Sources/App/AppDelegate.swift:1266-1278`：`feedActivePan` 调 `panMachine.mouseMoved(...)` 后 `_ =` 丢弃返回值，实际滚动量来自 `internalGridDelta(raw)` + `addGridPending`。
- `Sources/App/AppDelegate.swift:1493-1497`：`mouseUp` 的 `UpResult.finish(actions:releaseVelocity:)` 只用了 `releaseVelocity`，`actions` 丢弃。
- `Sources/Core/PanMachine.swift:108-148`：每次 move 都会走 `autoMoved`/`forcedMoved`/`changedActions` 并构造 `[Action]`。

成本：实测 0.124 µs/事件（主导轴，含数组构造），1000 Hz 约 0.012% CPU；属于“死计算 + 每事件一次小数组分配”，但绝对值很小。

预期收益：低于测量噪声；不建议为了性能单独重构。若要清理，可提供“只更新状态、不构造 Action”的入口，供生产路径使用，测试路径保留 Action 版本。

风险：中。`hasBegun*`、`lockedAxis`、`switchVotes`、`rangeUnknown` 重建序列等状态必须在两条入口保持一致，否则轴切换手感会变。

验证：全量自测 + 人工拖动/切轴。

### P-11 菜单打开时重复重建触发键子菜单

- `Sources/App/AppDelegate.swift:568-571`：`menuWillOpen` 先 `rebuildPanButtonMenu()`，再 `updateMenu()`。
- `Sources/App/AppDelegate.swift:509-519`：`updateMenu` 内又调 `rebuildPanButtonMenu()`。
- `Sources/App/AppDelegate.swift:573-595`：每次重建 `removeAllItems()`，创建 5 个 `NSMenuItem`，还为自定义项构造一个 `Set`。

成本：未测量；只在用户打开菜单时发生，单次微秒到几十微秒量级，对常驻性能无影响。

预期收益：删掉 `menuWillOpen` 里多余的一次调用即可，纯粹减少无谓分配。

风险：极低；需要确认菜单项状态显示不变。

验证：菜单截图/人工点开各子菜单；`menuRefreshCountForTesting` 计数。

### P-12 构建未开全模块优化

- `build.sh:28-36`：生产 App 使用 `swiftc -O`，没有 `-whole-module-optimization`；也不在参数里显式开 LTO。
- 同一份 29 个源文件、同一台机器实测：
  - 无 WMO：`564,760 B`，`__TEXT 245,760 B`，编译 7.25 s。
  - `-whole-module-optimization`：`440,344 B`（−22.0%），`__TEXT 212,992 B`（−13.3%），编译 3.04 s。
- 运行时收益（启动、页入、热路径内联）**未测量**。当前 `/Applications/Glide.app` 二进制为 `582,272 B`，与本次两份临时构建不同源/不同参数，不能直接对比。

预期收益：更小的 TEXT 段，可能减少冷启动页入与指令缓存压力；跨文件内联可能改善热路径。风险：低（Swift 标准构建选项），但需要跑完整自测与真机冒烟。

验证：改 `build.sh` 后比较 `size`、`vmmap -summary` 的 `__TEXT`/footprint、启动到菜单栏出现的耗时（`log stream` 加 signpost 或 `time` 包装，需另做）；人工确认平移/缩放/复制粘贴。

---

## 4. 微项与已排除（测过，不建议本轮改）

| 项 | 证据 | 实测 | 结论 |
|---|---|---|---|
| `samples` 用 `removeFirst()` 维护 80 ms 窗 | `PanMachine.swift:648-654` | 0.032 µs/事件 | 无需改；日志窗口只有 10–80 个样本 |
| `postWheelGrid` 构造后回读 point/fixed 字段 | `AppDelegate.swift:1701-1713` | `getIntegerValueField` ×2 共 0.011 µs | 无需改 |
| 每次触发键按下读自然滚动偏好 | `AppDelegate.swift:1453` | 0.459 µs/次 | 无需改 |
| `AXIsProcessTrusted()` 轮询 | `AppDelegate.swift:792-793` | 0.356 µs/次 | CPU 可忽略；只看唤醒（P-08） |
| 缩放每帧新建 `CGEventSource` | `GestureZoom.swift:11-13`；`CommandScrollZoom.swift:6-13` | 0.851 µs/次；125 Hz 约 0.11 ms/s | 可复用静态 source，但收益 <0.01% CPU |
| 键盘触发模式每个键事件 `CGEvent(source:nil)` 取光标 | `AppDelegate.swift:1203` | 未单独测量（CGEvent 创建 0.168 µs 量级） | 只在键盘触发模式，且每键一次，可忽略 |
| 调试日志格式化 | `DebugPan.log` autoclosure | 关闭时 0 次 `String(format:)`；开启 2.625 µs/行 | 设计正确，无需改 |
| `ProbeCache` LRU O(n) | `ScrollProbe.swift:12-62` | n ≤ 16，未单独测量 | 无需改 |

---

## 5. 未验证的假设与测量缺口

1. **17.0 MB 是物理足迹，不是 RSS。** 当前 RSS 约 61 MiB（共享库常驻页），物理足迹 18.8–19.3 MB。没有回退到 32ea8bc 重新构建运行来复现 17.0 MB，因为不能干扰主人正在使用的 Glide；若需精确对比，应在独立用户/独立副本上测，方法同上。
2. **tap 回调的系统级 IPC 成本未测量。** 分析进程无辅助功能/输入监控权限，无法创建同样的 tap 来计时；P-03 的收益是回调数量与风险，不是实测 CPU 百分比。方法：在 Glide 内加按事件类型的计数与 `CACurrentMediaTime` 包裹，跑 `Instruments` Time Profiler + 系统 trace。
3. **AX 探测延迟未测量。** `AXIsProcessTrusted()` 在分析进程为 false，无法对真实 App 执行 `probeSync`。方法：从已授权的 Terminal 运行 `./.build/GlideSelfTest --probe --at x,y`（`Sources/Tools/CLI.swift:23-63` 会打印 `duration` 与元素链），或在 `--debug-pan` 下看 `probe ... duration=%.1fms`。
4. **鼠标设备速率未知。** P-02 给的是 125 Hz / 1000 Hz 两个常见档位的换算，不是本机实测；可用 `hidutil`/厂商工具确认轮询率，或在 tap 回调里统计 1 s 内拖拽事件数。
5. **窗口数量只测了当前桌面（23 个）。** `CGWindowListCopyWindowInfo` 成本随窗口数增长；多显示器/多窗口桌面需要重测。
6. **长期内存增长未测。** 当前只观测了 45 分钟；没有做 24 h 驻留对比，无法区分正常缓存增长与泄漏。
7. **WMO 的运行时收益未测。** 只测了二进制大小与编译时间；启动时间和 footprint 需要另做 A/B。
8. **启动耗时未测。** 没有重启/启动第二份 Glide（会干扰正在使用的实例与辅助功能授权）。方法：在独立副本上 `log stream` + `os_signpost`，或 `time` 到菜单栏按钮出现。
9. **自由模式在真实使用中的占比未测。** 取决于各 App 的 AX 探测结果；Orca/Electron 常见 `rangeUnknown`，但需要 `--debug-pan` 采样确认。

---

## 6. 建议下一步

### 适合进下一版（行为不变，按收益排序）

1. **P-01 + P-04 合并做“探测路径收敛”**：平移起手复用 `AppKeyCache`（短 TTL）；`probeSync` 接收调用方已知的 appKey/point，避免二次窗口枚举；给 `probeSync` 加总时限；按 appKey 单飞。收益最大且都是后台/起手路径，不动手感。
2. **P-02 单 Timer 重新计时**：消除每个指针事件的 Timer 分配；配合 P-03 后收益更明显。
3. **P-03 按功能裁剪 tap mask**：鼠标触发时去掉键盘事件，复制粘贴关闭时去掉左键事件；捕获窗口按需临时扩 mask。需要新增 mask 矩阵测试。
4. **P-07 + P-11 + P-12 打包成 `chore(perf)`**：AsyncLog 懒分配、去掉菜单重复重建、`build.sh` 加 WMO；风险低，单独一个小 PR 即可验证。

### 需要人工验收手感/外观

5. **P-05 复制选区预检异步化**：改返回时机，必须在真实 App 中确认复制反馈与空选区行为。
6. **P-06 自由模式双轴合并**：必须确认 Orca/Electron/Figma 的滚动与惯性观感不变。
7. **P-03 的键盘触发模式**：打字延迟的改善需要人实际感受，不能只靠计数器。

### 建议暂缓

8. **P-08 权限轮询**：收益是唤醒次数，CPU 已可忽略；等有功耗测量需求再改。
9. **P-09 小缓存上限**：当前足迹的主要部分不是它们；可在 P-01 改 `AppKeyCache` 时顺手加上限。
10. **P-10 PanMachine Action 重构**：实测收益 0.012% CPU，重构状态机风险不划算；除非将来要做别的轴逻辑重构，否则不动。
11. **微项表**：除 P-07 外都不建议单独开 PR。

### 建议的提交拆分

- `perf(probe): 复用 appKey + probeSync 总时限 + 单飞`（P-01/P-04）
- `perf(prewarm): 单 Timer 静止防抖`（P-02）
- `perf(tap): 按触发键与复制粘贴裁剪 mask`（P-03）
- `chore(perf): 懒分配日志缓冲 + 菜单去重 + WMO`（P-07/P-11/P-12）
- `perf(copypaste): 异步选区预检`（P-05，人工验收）
- `perf(scroll): 自由模式双轴合并事件`（P-06，人工验收）

---

## 附录 A：测量方法与微基准源码

运行环境：macOS 26.6.2 (25G83)，Apple M4；所有微基准为独立 `swiftc -O -target arm64-apple-macos13.0` 进程，单线程，空载。

进程指标：

```sh
ps -o pid,rss,vsz,pcpu,pmem,etime,thcount -p <pid>
vmmap -summary <pid>          # Physical footprint / peak
footprint -p <pid>            # MALLOC_SMALL dirty 等分类
heap -s <pid>                 # 节点数、字节数、按类聚合
```

事件路径微基准（Timer 与窗口枚举）：

```swift
import Foundation
import CoreGraphics
import AppKit
import QuartzCore

func bench(_ name: String, _ n: Int, _ body: () -> Void) {
    for _ in 0..<max(1, n/10) { body() }
    let t0 = CACurrentMediaTime()
    for _ in 0..<n { body() }
    let dt = CACurrentMediaTime() - t0
    print(String(format: "%-44s per=%.3f us", (name as NSString).utf8String!, dt*1e6/Double(n)))
}

bench("Timer create+add+invalidate", 20000) {
    let timer = Timer(timeInterval: 0.3, repeats: false) { _ in }
    timer.tolerance = 0.03
    RunLoop.main.add(timer, forMode: .common)
    timer.invalidate()
}

let point = CGPoint(x: 500, y: 500)
bench("appKey(at:)", 2000) {
    if let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                kCGNullWindowID) as? [[String: Any]] {
        for info in windows {
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 1
            guard layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.contains(point) else { continue }
            let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            let bundle = NSRunningApplication(processIdentifier: pid_t(pid))?.bundleIdentifier
                ?? "pid:\(pid)"
            _ = "\(pid):\(bundle)"
            break
        }
    }
}
```

PanMachine 微基准需要把 `Sources/Core/{Physics,PanSupport,PanMachine,Trigger}.swift` 与一个 `main.swift` 一起编译；循环以 `dt = 0.001` 推进，`rawDelta = (2, 0)`，测 `mouseMoved` 单次耗时。

WMO 对比：

```sh
PROD=$(find Sources/Core Sources/Input Sources/Probe Sources/Actions Sources/UI Sources/App -name '*.swift' | sort)
xcrun swiftc -O -target arm64-apple-macos13.0 -framework AppKit -framework ApplicationServices \
  -framework CoreGraphics -framework QuartzCore $PROD -o /tmp/glide-noWMO
xcrun swiftc -O -whole-module-optimization -target arm64-apple-macos13.0 \
  -framework AppKit -framework ApplicationServices -framework CoreGraphics -framework QuartzCore \
  $PROD -o /tmp/glide-WMO
size /tmp/glide-noWMO /tmp/glide-WMO
```

本轮没有修改任何源码、测试、README、Cask 或版本号。
