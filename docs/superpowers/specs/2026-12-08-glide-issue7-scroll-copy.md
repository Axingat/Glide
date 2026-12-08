# 惯性别跨窗口 + 终端复制粘贴（issue #7）

## 意图

issue #7 报告三个问题：

1. 在窗口 A 触发平移并松手后，惯性滚动会跟着鼠标落到窗口 B。
2. 复制在 Terminal 等应用不生效；复制成功需要一次轻度触觉反馈。
3. README 未同步上述行为。

目标是让惯性归属于「松手时鼠标所在的窗口」，跨窗口时仍只滚原窗口；原窗口关闭/销毁就丢弃剩余惯性，绝不回退到当前鼠标下的窗口。复制/粘贴保持现有「左键 + 轻点右键 / 右键 + 轻点左键」手势，改为完整合成 `⌘C` / `⌘V`（含 Command 修饰键按下/抬起），只在复制真正成功时给一次轻度触觉。

## 目标

- 松手启动惯性时记录窗口：`CGWindowID`、owner pid、窗口 frame、松手点在窗口内的位置（anchor）。
- 动量帧不再无条件投递到鼠标当前位置：
  - 有绑定且窗口仍存在 → 只定向投递给绑定窗口，即使鼠标已在另一个窗口。
  - 绑定窗口关闭/销毁/最小化/离开当前空间 → 立即停止并丢弃剩余惯性。
  - 松手时没有解析到窗口 → 保持原有 cghid 投递（无窗口可绑定）。
- 拖动阶段行为不变：仍按鼠标当前位置投递；只有松手后的惯性使用绑定。
- 键盘/触摸板等非本工具产生的滚动完全不改，归属仍由系统按事件发生时的目标窗口处理。
- 复制成功（`NSPasteboard.changeCount` 变化）→ 一次 `NSHapticFeedbackManager` 触觉，复用系统最轻的 `.alignment` pattern；失败/取消/空选区零触觉、零徽标。
- 合成完整 `⌘C` / `⌘V`：Command flagsChanged 按下 → C/V keyDown/Up → Command flagsChanged 抬起，全部带自识别标记；修复只发带 flag 的字母键、在 Terminal 不生效的问题。
- README 与 DEVELOPMENT 同步行为、边界和人工验收方式。

## 非目标

- 不检测滚动容器是否真的到达内容边界（无通用 API）；到边界后事件仍只投递给原窗口，系统自然忽略，剩余惯性不会转移。
- 不改变普通滚轮、缩放、触发键、轴锁定策略。
- 版本升 1.3（`CFBundleShortVersionString`），README 下载文件名同步 `Glide-1.3.zip`；不 build/上传发布包、不改 Homebrew tap（`dist.sh` 回填 version/sha）、不开 PR、不合并 main。

## 关键设计

### 惯性窗口绑定

新增纯逻辑 `InertiaTarget` / `InertiaTargetPolicy`：

```swift
struct InertiaTarget: Equatable {
    let windowID: CGWindowID
    let pid: pid_t
    let frame: CGRect          // CG 全局坐标，左上原点
    let anchor: CGPoint        // 松手时鼠标在窗口内的位置
}

enum InertiaRoute: Equatable {
    case bound(InertiaTarget)
    case cursor                // 无绑定，回到旧行为
    case drop                  // 绑定窗口已消失
}
```

`InertiaTargetPolicy.route(targetAlive:)` 的决策与鼠标当前位置完全无关：有绑定就投递给绑定窗口；窗口不存活则 `drop`。自检直接覆盖「鼠标在 B、A 存活 → 仍投递 A」「A 关闭 → drop，不投递 B」。

`WindowTargetResolver` 用 `CGWindowListCopyWindowInfo`：

- `capture(at:)` 取鼠标点下最前面的 layer 0、非本进程窗口，记录 windowID / pid / bounds / anchor。
- `isAlive(_:)` 只查询该 windowID，确认仍存在、owner pid 一致且 `kCGWindowIsOnscreen`；关闭、最小化、隐藏、切空间都视为不可继续。
- 只在动量开始时绑定；每 100ms 最多检查一次存活，避免 125Hz 的 WindowServer IPC。

### 定向投递

新增 `SyntheticScroll.address(event, to:)`：设置事件 location 为 anchor，写入
`.eventTargetUnixProcessID`、`.mouseEventWindowUnderMousePointer`、
`.mouseEventWindowUnderMousePointerThatCanHandleThisEvent`，以及私有字段 51（目标窗口号）
与 58（路由标志），然后用 `postToPid` 投递。事件已带 `SyntheticScroll` 自识别标记，
自己的 tap 不会二次处理。窗口存活但已到边界时，事件只落在原窗口并被忽略，不会转投鼠标下的窗口。

拖动阶段调用 `postWheelGrid(target: nil)`，沿用 cghid；只有 `postGridMomentum` 传入绑定目标。

### 复制 / 粘贴

- `CopyPaste.finish(.copied)` 调用 `Haptic.light()`；`.skippedEmpty` / `.emptySelection` 不调用。
- `Haptic.light()` 使用 `NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)`。macOS 没有公开的 `light` pattern；`.alignment` 是系统提供的最轻反馈。
- `SyntheticKeyChord.events(for:)` 生成四步事件：Command flagsChanged down（keyCode 55, `.maskCommand`）→ 目标键 keyDown → 目标键 keyUp → Command flagsChanged up（flags 空）。App 侧仍用 `.cghidEventTap` 投递，并保留测试钩子记录主键事件。
- 成功判定、空选区预检、徽标、失败静默全部保持现状。

## 边界

- 松手时鼠标下没有普通窗口：不绑定，惯性按旧路径投递。
- 绑定窗口在惯性中被关闭：最多 100ms 后检测到并停止；这期间的定向事件因 windowID 失效被系统丢弃。
- 绑定窗口最小化/隐藏/切到其他桌面：按不可继续处理，停止惯性。
- 鼠标在惯性中移入窗口 B：B 不收到任何 Glide 合成事件；A 继续按绑定投递。
- 键盘触发平移：沿用同一套绑定；松手时 anchor 取当前鼠标位置。
- 触摸板/系统滚轮：不进入本流程，完全不变。

## 测试策略

自测二进制 `./.build/GlideSelfTest --self-test`：

- `InertiaTargetPolicy` 纯逻辑：
  - 绑定 A，鼠标点落在 B，A 存活 → `.bound(A)`。
  - A 已关闭 → `.drop`，不产生 `.bound(B)` 或 `.cursor`。
  - 无绑定 → `.cursor`。
  - reset 后 → `.cursor`。
- `SyntheticScroll.address`：事件 location = anchor；目标 pid / window 字段 / 私有 51、58 全部写入；仍然是自识别事件。
- AppDelegate 集成：
  - 注入「A 存活」时，动量帧记录投递目标 A 且引擎继续。
  - 注入「A 已关闭」时，下一步动量停止两个 `InertiaEngine`，不再合成事件。
- `SyntheticKeyChord`：四步事件顺序、keyCode、flags、`.flagsChanged`/`.keyDown`/`.keyUp` 类型、全部带标记。
- 现有复制成功/失败触觉测试保持一次 tick / 零 tick。

## 人工验收

1. 两个可滚动窗口 A/B，在 A 快速拖动松手，立刻把鼠标移进 B：B 完全不动，A 继续减速；到 A 的边界后自然停。
2. 惯性中关闭 A：剩余滚动停止，B 不动。
3. Terminal 中选中文字 → 左键按住 + 右键轻点：剪贴板更新、一次轻触觉；右键按住 + 左键轻点粘贴生效。
4. 复制失败/空选区：无触觉、无徽标。
