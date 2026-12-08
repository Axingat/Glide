# issue #7 实现计划：惯性窗口绑定 + 终端复制粘贴

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [x]`) syntax for tracking.

**Goal:** 惯性只投递给松手时所在的窗口；复制/粘贴发完整 ⌘C/⌘V，复制成功一次轻触觉；同步 README。

**Architecture:** `Sources/Core/InertiaTarget.swift` 放纯决策逻辑；`Sources/Probe/WindowTargetResolver.swift` 用 CGWindowList 捕获/探活；`Sources/Input/SyntheticEvents.swift` 增加窗口定向 stamping；`Sources/Input/SyntheticKeyChord.swift` 生成完整命令键序列；`AppDelegate` 在松手时绑定、动量帧按绑定投递并在目标消失时停止。实现前先写失败自检。

**Tech Stack:** Swift/AppKit、CGEvent、CGWindowList、现有自测二进制。

**Spec:** `docs/superpowers/specs/2026-12-08-glide-issue7-scroll-copy.md`

## Global Constraints

- 只改惯性/复制粘贴相关路径；拖动、普通滚轮、缩放、触发键、轴锁定不变。
- 所有合成事件带 `SyntheticScroll` 自识别标记。
- 不 build/上传发布包、不改 Homebrew、不开 PR、不合并 main。
- 现有 419 项自检必须继续全绿。

## Review Focus

1. 鼠标在 B 时惯性仍投递 A，不能因为 B 是当前鼠标窗口而改投。
2. A 关闭后必须停止，不能回退到 cghid 投递。
3. 拖动阶段仍按鼠标当前位置，不能提前绑定。
4. Terminal 复制必须收到真实 Command 按下/抬起，而不只是 C 键带 flag。
5. 空选区/失败仍零触觉、零徽标。

---

### Task 1: 失败测试

**Files:**
- Modify: `Sources/Tools/SelfTest.swift`

- [x] **Step 1:** 增加 `testInertiaWindowBinding`：
  - `InertiaTargetPolicy` 绑定 A、鼠标在 B、A 存活 → `.bound(A)`；A 不存活 → `.drop`；无绑定 → `.cursor`。
  - `SyntheticScroll.address` 后检查 location、target pid、window 字段 51/58。
  - AppDelegate 注入存活/关闭，启动动量后断言投递目标与停止行为。
- [x] **Step 2:** 增加 `testCommandChordShape`：四步事件顺序、类型、keyCode、flags、全部 marked。
- [x] **Step 3:** 运行 `./build.sh && ./.build/GlideSelfTest --self-test`，确认因缺少新类型/方法失败。

### Task 2: 惯性窗口绑定

**Files:**
- Add: `Sources/Core/InertiaTarget.swift`
- Add: `Sources/Probe/WindowTargetResolver.swift`
- Modify: `Sources/Input/SyntheticEvents.swift`
- Modify: `Sources/App/AppDelegate.swift`

- [x] **Step 1:** 实现 `InertiaTarget`、`InertiaRoute`、`InertiaTargetPolicy`。
- [x] **Step 2:** 实现 `WindowTargetResolver.capture(at:)` / `isAlive(_:)`，排除自身进程，检查 layer 0 与 onscreen。
- [x] **Step 3:** `SyntheticScroll.address` 写 location、target pid、91/92、51、58。
- [x] **Step 4:** `AppDelegate` 增加 `inertiaPolicy`、松手绑定、100ms 探活、`.drop` 停止、`.bound` 定向 `postToPid`；拖动阶段目标为 nil。
- [x] **Step 5:** 跑自检，绿。

### Task 3: 复制/粘贴

**Files:**
- Add: `Sources/Input/SyntheticKeyChord.swift`
- Modify: `Sources/UI/CursorBadge.swift`（`Haptic.light()`）
- Modify: `Sources/Actions/CopyPaste.swift`
- Modify: `Sources/App/AppDelegate.swift`（`postCommandKey`）
- Modify: `Sources/Tools/SelfTest.swift`

- [x] **Step 1:** 实现 `SyntheticKeyChord.events(for:)`（Command flagsChanged → 键 down/up → Command flagsChanged）。
- [x] **Step 2:** `AppDelegate.postCommandKey` 按序列投递，保留 `postedKeyForTesting` 为主键事件。
- [x] **Step 3:** `Haptic.light()` 用 `.alignment`；`CopyPaste` 成功路径调用，失败路径不调用。
- [x] **Step 4:** 跑自检，绿。

### Task 4: 文档与交付

**Files:**
- Modify: `README.md`、`docs/DEVELOPMENT.md`、`Info.plist`、`Sources/Tools/SelfTest.swift`

- [x] **Step 1:** README 增加惯性绑定窗口、原窗口关闭停止、复制触觉、Terminal ⌘C/⌘V，并把下载文件名改为 `Glide-1.3.zip`。
- [x] **Step 1b:** `CFBundleShortVersionString` 升 1.3；自检版本断言同步 1.3；cask 的 version/sha 留给 `dist.sh` 回填。
- [x] **Step 2:** DEVELOPMENT 同步实现细节、探活频率、定向字段与人工验收。
- [x] **Step 3:** `./build.sh` + `./.build/GlideSelfTest --self-test`，全绿。
- [x] **Step 4:** 提交并 push 当前分支，报告 SHA、测试输出、逐条验收证据。
