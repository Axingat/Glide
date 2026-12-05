# Wheel Inertia（侧键 2D 平移）

按住一个**可配置的鼠标按键** + 上下/左右移动，模拟 Mac 触控板的双轴滚动；松手后两轴各自带指数惯性。短按不动仍然重放一次该按键的点击。

- macOS 13+ / arm64
- Swift + AppKit，菜单栏常驻（`LSUIElement`，无 Dock 图标）
- **普通鼠标滚轮完全不处理**：不拦截、不合成、不加惯性，原样交给系统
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
"Wheel Inertia.app/Contents/MacOS/WheelInertia" --pan-harness
```

`--self-test` 只跑纯逻辑（平移状态机、目标策略矩阵、主导轴锁定、两轴惯性、按键捕获、迁移、滚轮零处理），不创建窗口，不需要辅助功能权限。`--pan-harness` 用透明测试窗口里的 `NSScrollView`，把 `PanMachine` 产生的真实水平/垂直事件直接投进去，对「不在末端 / 已到 maxX」做对比，并把光标 warp 到屏幕右缘构造 location 固定、raw delta 非零的拖动；还对比“自由 vs horizontalOnly”的水平带抖动 y 漂移；同样不需要辅助功能权限。

## 首次授权

1. 启动后菜单栏出现鼠标图标。点它，第一行是 `⚠️ 未获辅助功能权限 — 点此授权`。
2. 点击后会弹出系统授权提示，并打开 **系统设置 › 隐私与安全性 › 辅助功能**；在列表里打开 **Wheel Inertia**。
3. App 每 2 秒检查一次权限，授权后自动创建事件 tap，菜单显示 `✅ 辅助功能已授权`。

撤销权限同样会自动降级：停掉平移/惯性、销毁 tap、菜单回到未授权状态，不会崩溃。

## 菜单

```
⚠️/✅ 权限状态
启用侧键平移
────────────
平移惯性（侧键拖动）
  手感预设 >        标准 0.998 /ms（默认） / 快速 0.990 /ms
  最大速度 >        2–16 pt/ms（2000–16000 pt/s），默认 8（8000 pt/s）
  停止阈值 >        1–50 pt/s，默认 5（=0.005 pt/ms）
────────────
侧键平移（按住平移按键 + 拖动）
  平移按键 >        左/右/中/后退/前进/已探测的其他键号
  侧键灵敏度（两轴）> 0.5×–3.0×，默认 1.25×
  轴锁定 >          按目标（滚动条方向，默认） / 主导轴 / 自由（两轴都发）
  穿透模式 >        自动（默认：全目标无相位 continuous） / 手势（相位流，旧行为） / 滚轮格
  平移方向反转     默认关，覆盖两轴
────────────
恢复默认
退出 Wheel Inertia
```

设置保存在 `UserDefaults`（bundle id `local.wheel-inertia`）。**没有单独的滚轮平滑参数**。

## 平移按键

默认是**后退键**（`buttonNumber 3`）。菜单「平移按键」的候选：

```
平移按键 >
  左键 (0)
  右键 (1)
  中键 (2)
  后退 (3) ✓
  前进 (4)
  其他键 8          ← 只要 App 运行期间按下过，就会出现在这里
  ───────────
  学习/捕获按键…
  绑左右键会影响正常点击   （灰色提示）
```

- **学习/捕获**：点这一项后菜单关闭；下一次按下任意鼠标键（0–31）就会记录为平移按键，并吞掉这次点击。下次打开菜单会看到新的勾选。
- **其他已探测键号**：App 运行期间按下过的非 0–4 键会加入候选；重启后只保留当前平移按键（以及按下过的键会重新出现）。
- 允许绑到左键/右键，但这会拦截正常点击/拖动。菜单里有提示；如果绑完打不开菜单，终端恢复并重启：

```sh
defaults write local.wheel-inertia panButtonNumber -int 3
```

### 持久化与迁移

- 新键：`panButtonNumber`（0–31，默认 3）。
- 升级时如果新键不存在、旧的 `backButtonNumber` 存在，会沿用旧值并写入 `panButtonNumber`，不会丢失已确认的键号；其他设置不动。
- 旧 `panReverse` / `settingsVersion` 不再读取；方向改由系统自然滚动决定。

## 2D 平移与方向

- 按住平移按键 + 上下/左右拖动：水平与垂直各生成连续滚动事件。
- 平移期间用 `kCGMouseEventDeltaX/Y` 的 raw delta 累计，不再只靠光标 `location` 差值；光标贴屏幕边缘、位置被钳住时仍能继续滚。
- 方向读全局 `com.apple.swipescrolldirection`（1 = 自然；缺键按自然=1）：
  - 自然滚动：向上拖 = 触控板双指上推同方向，向右拖 = 内容跟着手走（视口向左滚）。
  - 关闭自然滚动：两轴自动反过来。
  - 「平移方向反转」再整体反相，覆盖两轴，默认关。
- 每次按下平移按键时会重新读取自然滚动设置；在系统设置里切换后，下一次按住即生效。
- **轴锁定（默认按目标）**：按下触发键时后台 AX 探测光标下目标的滚动条方向：
  - `horizontalOnly`：强制只发 axis2；竖向抖/斜移忽略。
  - `verticalOnly`：强制只发 axis1。
  - `both` / 探测失败 / 超时：走主导轴逻辑——累计 6 pt 后锁主轴，锁定前不发；次轴一律 0；每个事件次轴 >1.5×主轴且连续 3 个事件才切换。
  - `none`（无滚动条、无限画布、自绘滚动）：自由两轴都发，不限制斜移。
  - `rangeUnknown`（有 AXScrollArea 但 AX 没有 scrollbar/range，Orca/Electron 常见）：按自由两轴处理。
  - **默认所有 probe 结果（none / rangeUnknown / both / 单轴）都走无相位滚轮格**：`continuous=1`、`scrollPhase=0` / `momentumPhase=0`；Chromium/Finder/Edge 都按普通滚动处理。只有菜单手动选「手势（相位流）」才走 Began/Changed/Ended。
  - 拖动阶段由固定 **8ms** timer 排空，每轴每 tick 最多 10pt（约 1250pt/s），超出部分结转；27pt 拆成 10 + 10 + 7，不并帧、不丢，第一个输入立即出首 tick。
  - **松手后动量不走队列、不受 10pt/tick 限制**：每 8ms 直接发 `v × dt`（亚像素交给 fixed），v 单调衰减；松手时把未发完的拖动积压折算进初速（`v0 = 拖动速度 + backlog/8ms`），初速默认封顶 8000pt/s（菜单最大速度可配）。
  - 非自由模式**一帧只发一个轴**；锁定轴的次轴位移直接丢弃不 flush；自由模式（`none`/`rangeUnknown` 或轴锁定=自由）才双轴同帧，并各自限速。切轴日志：`axis switch horizontal→vertical reason=...`。
  - 亚像素用 fixed 承载：每帧 `points` 可不足 1 点，`point` 取整、`fixed = points*65536/10`（16.16 定点）；只有 point 与 fixed 都为 0 且无相位时才跳过。
  - 三个 delta 字段按 OpenLogi 写序写满：整数行 → fixed-point → point，point 最后写保证像素精度；投放用 `.cghidEventTap` + `CGEventSource(stateID: .hidSystemState)`。
  - 惯性阈值 5 pt/s；跨阈值前那帧即使 <1 点也发完再停，之后不再发；松手后每帧距离强制非递增。无相位模式没有 ended；手动手势模式保留原 ended 收尾。
  - 自由模式加次轴死区：`|minor| < 20% × |major|` 时次轴发 0；真 45° 斜拖两轴都发。
  - 手势模式（菜单开关）仍保留 `none`/`rangeUnknown` 停顿重建：连续移动不重建；≥120ms 无位移后下一帧补 `ended` + 新 `began`。默认无相位模式不需要重建。
  - 手势开始先用**同一 App（pid + bundle id）的缓存**立即定策略（TTL 45s）；没有缓存则先按自由两轴立即发，AX 探测在后台，结果只影响后续帧。菜单可手动选“主导轴”或“自由”绕过探测。
  - App 激活后 200ms、鼠标进入新 App 窗口（同 App 1s 节流）、启动后当前前台 App 各做一次后台预热；同一 App 失败/超时最多 2 次/30s，pan active 时跳过。预热只写缓存，不阻塞事件 tap；日志行 `probe prewarm app=... result=... elapsed=...`。
  - `both` 的 6 pt 判定期只累计不发送；判定完成后用 `.began` 把这 6 pt 按主轴补发，位移不丢。

## 诊断：侧键平移到底发没发、Finder 收没收到

### 日志（默认写盘）

每次启动都会写 `/tmp/wheel-inertia-debug-pan.log`，不需要特殊参数；`--debug-pan` 只是额外打到 stdout。

```sh
pkill -f 'Wheel Inertia.app/Contents/MacOS/WheelInertia'; open "Wheel Inertia.app"; tail -f /tmp/wheel-inertia-debug-pan.log
```

- 首行打印 `ax=` / `post=` / `natural=` / `axisLock=` / `passthrough=` / 平移按键和灵敏度；先确认 `ax=true` 且 `post=true`（没有就去菜单授权；ad-hoc 重建后授权可能失效）。`axisLock=target` 时还会打印 AX 探测结果/耗时/缓存。
- 每帧 emit 行包含 `mode=gesture|wheelGrid`、axis、delta、point/fixed、连续/phase、`dt=` 帧间隔；另有 `axis switch ... reason=...`、`gesture start mode=... entered=1`、`grid tick`、`switch gesture→wheelGrid`、`rebuild-sequence`、首个 action 耗时、`probe prewarm ...` 和 probe 完成耗时。
- gesture momentum 的 0 delta 不再发；低于阈值只补一次 ended，grid 模式完全没有 momentum phase；无相位模式也不发空 ended。
- 拖动时打印光标 `point=(x,y)` 与 `raw=(x,y)`（`kCGMouseEventDeltaX/Y` 原始相对位移）、`action ... pixels=`、实际发出的 `emit gesture ... point1= point2= scrollPhase=`，以及被吞的 `swallow down/up/drag button=`。
- 在 Finder 列视图末端复现时，日志能直接分开：
  - 有 `emit gesture axis=horizontal ... point2=负`（自然=0 右拖）但 Finder 不动 → 事件已发，末端边界；
  - 没有 `emit` 或 `skip zero-pixel` → 我们没发/没凑出像素；
  - 不在末端也不动 → 目标 App 不接受这类合成事件。

### `--probe`（AX 目标探测）

```sh
"Wheel Inertia.app/Contents/MacOS/WheelInertia" --probe
"Wheel Inertia.app/Contents/MacOS/WheelInertia" --probe --at 600,400
```

输出光标下元素链、`kAXHorizontalScrollBarAttribute` / `kAXVerticalScrollBarAttribute`、`AXScrollBar` 的 orientation、最终 `horizontalOnly / verticalOnly / both / none / rangeUnknown`、耗时和缓存命中。没有 scrollbar 但有 `AXScrollArea` 时记为 `rangeUnknown`，链上会标 `rangeUnknown=yes`。需要辅助功能授权；探测在后台队列，主事件 tap 不等待 AX。诊断日志会打印缓存/默认判定耗时、首个 action 耗时和 probe 完成耗时。

### `--pan-harness`

```sh
"Wheel Inertia.app/Contents/MacOS/WheelInertia" --pan-harness
```

输出 `NSScrollView` 的 `contentView.bounds.origin.x`：不在末端时右/左拖都移动；滚到 `maxX`（3700）后继续往右，`origin.x` 会越界（橡皮筋），往左则离开末端。每个用例使用独立的透明窗口，不读辅助功能权限。

还会把光标 warp 到屏幕右缘，构造 `location=1919, raw delta=8` 的连续拖动：旧的纯位置差路径 0 动作，raw 路径 6 帧累计 48，`NSScrollView` 首帧 1000→1008；用来防止「边缘位置不动 → dx=0」回归。

同一复现台做水平拖动带 5 pt 竖向抖动：自由档 `bounds.origin.y` 从 50 漂到 45，`horizontalOnly` 探测后保持 50；用来防止次轴漂移回归。

## 物理模型（只作用于平移）

- 直接拖动阶段用 `kCGScrollWheelEventScrollPhase`：`began → changed → ended`，每轴独立开始/结束。
- 松手时每个轴的速度从 pt/s 换算成 pt/ms，各自启动一个 `InertiaEngine`：
  - 速度单位 **pt/ms**；指数衰减 `v ← v × rate^dt`，位移 `Δ = v × (rate^dt − 1) / ln(rate)`。
  - 标准 `0.998 /ms` / 快速 `0.990 /ms`；停止阈值默认 `0.005 pt/ms`；封顶默认 `8 pt/ms`。
  - 两个轴互不影响：哪个轴有速度就滑哪个，独立停止。
  - 轴锁定“按目标/主导轴”时松手只沿当前锁定的轴启动惯性，次轴速度为 0（目标强制单轴时同样）；“自由”时两轴都启动，但次轴小于主轴 20% 时归零。
  - 松手初速 = 释放速度 + 未发完 backlog / 8ms，再受“最大速度”封顶；初速到停止阈值前每 8ms 直接按衰减速度发事件，不再经过拖动队列。
- 定时器只决定发事件节奏（约 120 Hz）；物理用真实 `CACurrentMediaTime` dt，60/120/240 Hz 总位移一致（自测验证）。

参考（平移惯性，到 0.005 pt/ms 停止）：

| 预设 | v0 | 总滑行 | 时长 |
| --- | --- | --- | --- |
| 标准 0.998/ms | 2.000 pt/ms | 996.5 pt | 2.99 s |
| 快速 0.990/ms | 2.000 pt/ms | 198.5 pt | 0.60 s |

## 真鼠标试法（只能人工验）

**先退出 Mos / SmoothScroll / Mac Mouse Fix 等会改写鼠标事件的工具。**

1. 打开一个可横向/纵向滚动的区域（Safari 宽网页/长网页、Preview PDF、Finder）。
2. 菜单「平移按键 > 学习/捕获」，按一下你想用的键（例如后退键）。
3. 按住该键，向上/下/左/右拖动：
   - 自然滚动开启时方向跟手（向上拖=内容上移/视口下滚；向右拖=内容右移/视口左滚）；
   - 松手后：轴锁定“自动”只沿当前主轴指数减速；“自由”两轴各自减速。
4. 在系统设置切换「自然滚动」，再按住拖动：方向应自动反过来。
5. 打开「平移方向反转」：两轴方向同时反过来；再关掉恢复。
6. 打开「轴锁定」：默认“按目标”，在只有横滚/只有竖滚/两者都有的窗口分别拖动；无限画布应能斜拖。切到“主导轴”或“自由”可手动覆盖。
7. 快速短按（不移动）：该按键的点击应被重放，例如后退键仍然后退。
8. 按其他鼠标键（前进、中键等）：完全不受影响，也不会触发平移。
9. 菜单关掉「启用侧键平移」：所有鼠标事件恢复原生行为，App 不再拦截。

## 已知坑

- **绑左右键会影响正常点击/拖动**：所有左/右键按下都会进入平移判定。菜单有提示；打不开菜单时用上面的 `defaults write ... panButtonNumber -int 3` 恢复。
- **学习/捕获会吞掉下一次点击**：点「学习/捕获」后按下的那个键不会触发它原本的动作；这是为了捕获键号。
- **合成 momentum/scroll 事件并非所有 App 都认**：Electron/游戏/远程桌面/部分 Java 应用可能表现异常；这是目标 App 的事件处理差异。
- **短按判定靠 3 点 / 250 ms**：手抖超过 3 点会被当成平移，长按超过 250 ms 则不会再触发点击重放。
- **自然滚动是全局设置**：切换后下一次按住平移按键生效，不需要重启 App。
- **ad-hoc 签名 + TCC**：每次重新构建 `Wheel Inertia.app` 的代码签名都会变，辅助功能授权可能失效；到系统设置里删掉旧条目再重新添加。
- **安全输入 / 全屏独占应用**：事件 tap 可能收不到事件；此时不会拦截也不会合成。
- **键号范围 0–31**：学习模式只捕获这个范围；其他键号不会绑定。
- **普通滚轮不处理**：没有任何滚轮平滑/惯性；滚轮事件甚至不在事件 tap 的 mask 里。
- **HID 无相位 wheel 与 Accessibility Zoom**：OpenLogi 记录过 HID 投无相位 wheel 会劫持「按住修饰键滚动缩放」；本工具不接管普通滚轮、也不实现 zoom 事件类型，这一层刻意不进。若系统开启该缩放，按住其修饰键滚轮仍走系统原逻辑。

## 明确不做

滚轮平滑/惯性、每应用规则、滚轮反向、滚到底循环、手势录制、快捷键。

## License

MIT，见 [LICENSE](LICENSE)。
