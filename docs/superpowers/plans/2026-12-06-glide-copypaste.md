# Glide 复制/粘贴交互重设 实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 复制改为「按住左键 + 轻点右键」，粘贴改为「按住右键 + 轻点左键」，中键还给系统，成功/失败有触觉与菜单栏图标反馈。

**Architecture:** 组合键判定都在 `Sources/Actions/CopyPaste.swift` 里，由 `EventTap` 把三种鼠标事件分派进来；成功与否用 `NSPasteboard.changeCount` 判定；反馈走 `Sources/UI/StatusItem.swift` 的临时图标与 `NSHapticFeedbackManager`。

**Tech Stack:** Swift/AppKit、CGEvent、现有 `Settings`（Codable + 迁移）、现有 `StatusItem`、现有自测二进制。

**Spec:** `docs/superpowers/specs/2026-12-06-glide-copypaste-design.md`

## Global Constraints

- 仅 macOS 13+ / arm64；不改平移、缩放、普通滚轮行为。
- 复制/粘贴发出的按键事件带现有自识别标记；tap 跳过自己的事件。
- 复制后**不折叠选区**：不发 `←`、不合成单击、不提供菜单开关。
- 中键不再被拦截（`otherMouseDown/Up` 的 buttonNumber 2 直接放行）。
- 单次手势阈值：复制 = 右键按下 <250 ms 且位移 <4 pt；粘贴 = 右键按下后累计位移 ≤3 pt。位移取 `kCGMouseEventDeltaX/Y` 累计。
- 发布构建不含 `Tools/`；实现阶段只编译 + 单测，不启动 App、不发版。

## Review Focus

1. 按住右键拖动中误点左键 → 必须判为平移，不能粘贴 → 断言位移 >3 pt 后左键零副作用。
2. 右键轻点时误开上下文菜单 → 断言右键 up 被吞且不重放。
3. 粘贴板没变（空选区）仍报成功 → 断言 `changeCount` 未变时走失败反馈。
4. 复制后仍发额外按键 → 断言除 `⌘C` 外零事件。
5. 中键仍被吞 → 断言 `buttonNumber == 2` 的事件原样返回。

---

### Task 1: 复制组合键 + 成功判定

**Files:**
- Modify: `Sources/Actions/CopyPaste.swift`（重写判定）
- Modify: `Sources/Input/EventTap.swift`（把 `leftMouseDown/Up`、`rightMouseDown/Up` 分派进来）
- Modify: `Sources/Tools/SelfTest.swift`

**Interfaces:**
- Produces: `enum CopyOutcome { case copied, emptySelection }`；`mutating func handleLeftDown(at t: TimeInterval)`、`handleRightDown(at:)`、`handleRightUp(at:) -> CopyOutcome?`、`reset()`；`CopyPaste.performCopy() -> CopyOutcome`（内部读 `NSPasteboard.general.changeCount` 前后对比并发 `⌘C`）。

- [ ] **Step 1: 写失败测试**：`testCopyChordTriggers`（leftDown → rightDown → 200 ms → rightUp → 返回 `.copied` 且发过一次 keyCode 8 + maskCommand）；`testCopyChordTooSlow`（>250 ms 不触发）；`testCopyChordMoved`（位移 5 pt 不触发）；`testCopyEmptySelection`（mock pasteboard changeCount 不变 → `.emptySelection`）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现**判定与 `⌘C` 发送（自识别标记；只发 keyDown+keyUp，不碰选区）。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: 提交** `feat(copypaste): 左键+右键轻点复制`。

### Task 2: 粘贴组合键 + 平移守卫

**Files:**
- Modify: `Sources/Actions/CopyPaste.swift`、`Sources/Input/EventTap.swift`、`Sources/Tools/SelfTest.swift`

**Interfaces:**
- Consumes: `PanMachine` 的当前位移累计（只读，或由 `EventTap` 传入 `cumulativeDisplacement`）。
- Produces: `mutating func handleRightDown(at:)`、`func notePanDisplacement(_ dx: CGFloat, _ dy: CGFloat)`、`handleLeftDownWhileRightHeld() -> Bool`（true = 粘贴并吞掉左键）。

- [ ] **Step 1: 写失败测试**：`testPasteChordTriggers`（rightDown → leftDown，位移 0 → 发 `⌘V` 并吞左键）；`testPasteChordBlockedByPan`（位移 4 pt → 不粘贴、左键放行）；`testPasteResets`（rightUp 后状态清零）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现**（`⌘V` keyCode 9 + maskCommand，带自识别标记）。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: 提交** `feat(copypaste): 右键+左键轻点粘贴`。

### Task 3: 中键交还系统

**Files:**
- Modify: `Sources/Input/EventTap.swift`、`Sources/Tools/SelfTest.swift`

- [ ] **Step 1: 写失败测试**：`testMiddleClickPassesThrough`（`otherMouseDown/Up` 且 `buttonNumber == 2` → 原事件返回、无合成）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现**：删掉中键粘贴分支。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: 提交** `refactor(copypaste): 中键恢复原生`。

### Task 4: 反馈（触觉 + 图标）

**Files:**
- Modify: `Sources/UI/StatusItem.swift`（`flash(_ kind: FlashKind, for: TimeInterval)`）
- Modify: `Sources/Actions/CopyPaste.swift`（调用）
- Modify: `Sources/Tools/SelfTest.swift`

**Interfaces:**
- Produces: `enum FlashKind { case success, failure }`；`StatusItem.flash(kind, duration: 0.4)`；`Haptic.tick()`（包装 `NSHapticFeedbackManager`，可注入 mock）。

- [ ] **Step 1: 写失败测试**：`testCopySuccessFlashes`（`.copied` → `flash(.success)` 一次 + `Haptic.tick()` 一次）；`testCopyEmptyFlashesFailure`（`.emptySelection` → `.failure`，无 tick）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现**图标临时替换 + 0.4 s 恢复（用现有 StatusItem 的 button image，不新增窗口）。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: 提交** `feat(copypaste): 成功/失败反馈`。

### Task 5: 菜单与设置收敛

**Files:**
- Modify: `Sources/UI/MenuBarController.swift`、`Sources/Core/Settings.swift`、`Sources/Tools/SelfTest.swift`

- [ ] **Step 1: 写失败测试**：`testCopyPasteMenuSingleItem`（`复制粘贴 ▸ 开 / 关`，无「折叠选区」）；`testCopyPasteSettingPersists`；`testRemovedCollapseKeyIgnored`（旧 JSON 带 `collapseSelection` 不报错、被忽略）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现**菜单与设置（删除折叠键与相关分支）。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: 提交** `feat(copypaste): 菜单收敛`。

### Task 6: 文档、版本、构建

**Files:**
- Modify: `README.md`、`Info.plist`（1.2 / build 3）、`dist.sh`（版本自动读 plist，无需改）

- [ ] **Step 1: 更新 README**：复制/粘贴新手势（组合键镜像）、中键恢复、反馈说明、无折叠。
- [ ] **Step 2: 版本升 1.2 / 3**。
- [ ] **Step 3: `./build.sh` + `.build/GlideSelfTest`** 预期全绿。
- [ ] **Step 4: `./dist.sh`** 产出 `dist/Glide-1.2.zip|dmg|sha256.txt`（不发 release）。
- [ ] **Step 5: 提交** `docs+chore: 1.2 复制粘贴新交互`，回报提交号、自测数、产物 sha256。

## 自审记录

- 规格覆盖：复制（Task 1）、粘贴（2）、中键（3）、反馈（4）、菜单（5）、文档与打包（6）。
- 类型一致：`CopyOutcome` 仅 Task 1 定义、Task 4 消费；`FlashKind` 仅 Task 4。
- 已知待真机标定：右键轻点阈值 250 ms / 4 pt 可能需要按手感微调（Task 6 后由主人验）。
