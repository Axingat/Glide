# Glide 缩放（右键 + 滚轮，捏合手势）实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 按住触发键（默认右键）时滚动滚轮 → 向 Figma 类画布应用发送捏合手势实现放大/缩小，并提供 ⌘+滚轮退路。

**Architecture:** 在事件 tap 的 `scrollWheel` 分支加一道门控：触发键按下且缩放模式为捏合时，吞掉滚轮事件、喂给新的 `ZoomEngine` 累积成 `magnification`，由 8 ms 帧驱动 `GestureZoom` 发出 `NSEventTypeGesture`(29) 私有事件；`⌘+滚轮` 模式改为复用现有无相位滚动通道并加 `Command` 修饰。

**Tech Stack:** Swift/AppKit、CGEvent、现有 8 ms `GridPacer`、现有 `SyntheticEvents` 自识别标记、现有 Codable `Settings`。

**Spec:** `docs/superpowers/specs/2026-12-05-glide-zoom-design.md`

## Global Constraints

- 仅 macOS 13+ / arm64；不改动现有平移、复制粘贴、普通滚轮放行行为。
- 合成事件必须带现有 `SyntheticEvents` 的 UserData 魔数，tap 跳过自己的事件。
- `Core/` 只 import Foundation；`UI/` 不直接调用 `CGEvent`。
- 私有手势字段（一次写死，不散落）：事件类型 29；`gestureSubtype` field 0x6E = 0x08；`kCGEventGestureHIDType` field 110；magnification field 113；相位 field 132（IOHIDEventPhaseBits：1 began / 2 changed / 4 ended / 8 cancelled）。
- 一格滚轮 = 0.05 magnification；单帧封顶 0.25；滚轮停 100 ms 发 ended。
- 发布构建不包含 `Tools/`；`--self-test` 由 `.build/GlideSelfTest` 跑。
- 实现阶段只编译 + 单测；**不启动 App、不做真机验证**（主人执行）。

## Review Focus

1. **触发键按下的同时滚轮落到底层 App**：门控不严会导致同一次滚动既缩放又滚动 → 断言事件被吞。
2. **手势不 ended**：滚轮停止后没有 ended，画布可能卡在半途缩放 → 断言 idle 100 ms 后发出 ended。
3. **自识别失效**：合成捏合事件被自己的 tap 吞掉 → 断言 `isMine` 命中即放行。
4. **触发键被用户改成非右键**：缩放不该跟着换键，也不该抢键 → 断言缩放固定绑右键。
5. **捏合在目标 App 无效**：退路模式必须可用 → 断言 ⌘+滚轮模式产生带 Command 的滚动事件。

---

### Task 1: 捏合事件合成器

**Files:**
- Create: `Sources/Input/GestureZoom.swift`
- Modify: `Sources/Tools/SelfTest.swift`（新增断言）

**Interfaces:**
- Produces: `enum ZoomPhase { case began, changed, ended }`；`enum GestureZoom { static func post(magnification: Double, phase: ZoomPhase) -> CGEvent? }`（返回用于断言的 event，实际投放由调用方 `event.postToTap()` 完成）。

- [ ] **Step 1: 写失败测试**：`testGestureZoomEventShape` —— 断言返回的 event：`type == 29`、`gestureSubtype(0x6E) == 0x08`、field 113 == magnification、field 132 == 1/2/4（三次调用）、`SyntheticEvents.isMine(event) == true`。
- [ ] **Step 2: 跑测试确认失败**（`.build/GlideSelfTest` 编译失败或断言失败）。
- [ ] **Step 3: 实现 `GestureZoom.post(magnification:phase:)`**：`CGEvent(source: .combinedSessionState)` 构造类型 29，写上述字段，打 UserData 魔数，投放位置 `.cgSessionEventTap`（由调用方 post）。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: 提交** `feat(zoom): 捏合事件合成器`。

### Task 2: 缩放累积引擎

**Files:**
- Create: `Sources/Core/ZoomEngine.swift`
- Modify: `Sources/Tools/SelfTest.swift`

**Interfaces:**
- Produces: `struct ZoomFrame { let magnification: Double; let phase: ZoomPhase }`；`struct ZoomEngine { mutating func consume(wheelPoints: Double, at now: TimeInterval) -> [ZoomFrame]; mutating func flush(at now: TimeInterval) -> [ZoomFrame] }`。`wheelPoints` 为像素位移，正=放大。

- [ ] **Step 1: 写失败测试**：`testZoomAccumulation`（1 格=0.05、连续 3 格在 8 ms 内 → began+changed、总量 0.15）；`testZoomFrameCap`（一次 10 格 → 单帧 ≤0.25）；`testZoomEndedAfterIdle`（100 ms 无输入 → 一帧 ended，重复 flush 不再产出）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现**：积分 `magnification = points / 20.0`（即 1 点 = 0.05，60 pt/格 → 3 点/格按实际滚轮 delta 换算，具体系数写成常量 `magnificationPerPoint = 0.0016`），单帧封顶 0.25，状态机 began/changed/ended。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: 提交** `feat(zoom): 缩放累积与相位状态机`。

### Task 3: 事件 tap 门控

**Files:**
- Modify: `Sources/Input/EventTap.swift`（`scrollWheel` 分支，约 2100 行处）
- Modify: `Sources/App/AppDelegate.swift`（8 ms 帧驱动接入）
- Modify: `Sources/Tools/SelfTest.swift`

**Interfaces:**
- Consumes: `ZoomEngine`、`GestureZoom`、`SyntheticEvents.isMine`、现有 `triggerActive` 状态。
- Produces: `func handleZoomScroll(_ event: CGEvent) -> Unmanaged<CGEvent>?`。

- [ ] **Step 1: 写失败测试**：`testWheelPassThroughWhenTriggerUp`（触发键未按 → 返回原 event）；`testWheelSwallowedWhenTriggerDown`（触发键按下 + 捏合模式 → 返回 nil 且 ZoomEngine 收到位移）；`testSyntheticZoomNotSwallowed`（`isMine` 命中 → 放行）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现门控与 8 ms 帧驱动**：仅在 `zoomMode == .pinch && triggerHeld` 时吞滚轮并 `consume`；帧到点则 `GestureZoom.post` 并投放；flush 时发 ended。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: 提交** `feat(zoom): 右键按住时滚轮转捏合`。

### Task 4: ⌘+滚轮退路模式

**Files:**
- Create: `Sources/Input/CommandScrollZoom.swift`
- Modify: `Sources/Input/EventTap.swift`、`Sources/Tools/SelfTest.swift`

**Interfaces:**
- Produces: `enum CommandScrollZoom { static func post(points: Double) -> CGEvent? }`；`Settings.ZoomMode { case pinch, commandScroll }`。

- [ ] **Step 1: 写失败测试**：`testCommandScrollShape`（`continuous == 1`、`scrollPhase == 0`、`momentumPhase == 0`、`flags.contains(.maskCommand)`、`pointDeltaAxis1 == points`）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现**：复用现有三字段写法（line→fixed→point，point 最后），加 `.maskCommand`。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: 提交** `feat(zoom): ⌘+滚轮退路`。

### Task 5: 菜单与设置

**Files:**
- Modify: `Sources/UI/MenuBarController.swift`、`Sources/Core/Settings.swift`、`Sources/Tools/SelfTest.swift`

**Interfaces:**
- Consumes: `Settings.ZoomMode`。
- Produces: 菜单顶层新增 `缩放 ▸ ●捏合 / ⌘+滚轮`（2 项）；`settings.zoomMode` 默认 `.pinch`。

- [ ] **Step 1: 写失败测试**：`testZoomMenuStructure`（顶层含「缩放」，子菜单 2 项、顺序、默认勾选捏合）；`testZoomModePersists`（写读一致、旧配置缺键时取默认）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现**菜单与设置持久化（沿用现有 Codable `Settings` + 迁移表）。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: 提交** `feat(zoom): 菜单与设置`。

### Task 6: 日志、文档、版本

**Files:**
- Modify: `Sources/Input/DebugLog.swift`（语义事件：zoom begin/end、模式切换，只在 `--debug-zoom` 下）
- Modify: `README.md`（使用说明：右键+滚轮缩放、两种模式、已知限制）
- Modify: `Info.plist`、`dist.sh`（版本 1.1）

- [ ] **Step 1: 写失败测试**：`testZoomLoggingGated`（默认关闭时零写盘；开启时一次 begin/end 各一行）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现**日志与文档、版本 1.1。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: 提交** `docs: 缩放说明；chore: 1.1`。

### Task 7: 构建、打包、发布

**Files:**
- Modify: `homebrew-glide/Casks/glide.rb`（version/sha256 由 `dist.sh` 回填）

- [ ] **Step 1: `./build.sh`** 预期：编译通过、产生 `Glide.app` 与 `.build/GlideSelfTest`。
- [ ] **Step 2: `.build/GlideSelfTest`** 预期：全部通过（含新增 zoom 用例）。
- [ ] **Step 3: `./dist.sh`** 预期：`dist/Glide-1.1.zip`、`dmg`、`sha256.txt`。
- [ ] **Step 4: 推送 main 与 tap**（`git push origin HEAD:main`、tap 仓 commit+push、`gh release create v1.1`）。
- [ ] **Step 5: 提交/回报**：提交号、self-test 数、release 链接、cask sha。

## 自审记录

- 规格覆盖：触发（Task 3）、捏合合成（1）、累积/相位（2）、⌘ 退路（4）、菜单（5）、日志文档版本（6）、分发（7）。
- 类型一致：`ZoomFrame/ZoomPhase/ZoomMode` 在 1–5 一致；`GestureZoom.post` 在 1 定义、3 使用。
- 未决：`magnificationPerPoint` 的真实手感系数需真机标定（Task 6 的 `--debug-zoom` 日志供主人调），实现时取 0.0016 起步。
