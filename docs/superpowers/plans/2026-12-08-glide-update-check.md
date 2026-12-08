# Glide 版本显示与更新检测 实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 菜单显示运行中 App 的版本；手动/自动检查 GitHub 最新 release，正确处理新版本、已最新与各类失败，自动检查 24h 节流。

**Architecture:** 纯逻辑集中在 `Sources/Core/Version.swift`（`SemanticVersion`、`ReleaseInfo`、`UpdateThrottle`、`UpdateChecker.evaluate`、`UpdateCheckStore`）；`AppDelegate` 只持有菜单项、发起异步请求、更新菜单并弹 `NSAlert`。

**Tech Stack:** Swift 5、AppKit、Foundation `URLSession`、现有 `SelfTest`、`build.sh`。

**Spec:** `docs/superpowers/specs/2026-12-08-glide-update-check-design.md`

## Global Constraints

- 仅 macOS 13+ / arm64；不启动 GUI、不安装、不运行 App。
- 不 bump `Info.plist` 版本、不打 tag、不发 release、不改 homebrew tap。
- 新增网络只允许 `https://api.github.com/repos/Axingat/Glide/releases/latest`。
- 生产构建不含 `Tools/`；自测二进制须全绿。

## Review Focus

1. `1.10 > 1.9` 的逐段数字比较；`1.3-beta < 1.3`；`1.3 == 1.3.0`。
2. 非 200、断网、坏 JSON 都映射为失败，不得被当成「已最新」。
3. 自动检查 24h 内不再请求；手动检查永远请求。
4. 自动检查发现已最新或失败时必须静默，只有新版本弹窗。
5. 版本展示读取 `CFBundleShortVersionString`，不得硬编码。

---

### Task 1: 版本与 release 纯逻辑

**Files:**
- Create: `Sources/Core/Version.swift`
- Modify: `Sources/Tools/SelfTest.swift`

**Interfaces:**
- Produces: `SemanticVersion(raw:)`、`Comparable`；`ReleaseInfo.parse(_:) throws`；`UpdateChecker.evaluate(data:response:error:currentVersion:) -> Result<UpdateOutcome, UpdateCheckError>`；`UpdateThrottle.shouldCheck(lastCheck:now:)`；`UpdateCheckStore`；`AppVersion.current(bundle:)`。

- [ ] **Step 1: 写失败测试**：`testVersionComparison`、`testReleaseParsing`、`testUpdateEvaluation`、`testUpdateThrottle`。
- [ ] **Step 2: 跑 `.build/GlideSelfTest --self-test` 确认失败**。
- [ ] **Step 3: 实现纯逻辑**，`UpdateChecker` 的网络请求委托 `evaluate`。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: 提交** `feat(update): 版本比较与 release 解析`。

### Task 2: 菜单版本与检查更新入口

**Files:**
- Modify: `Sources/App/AppDelegate.swift`
- Modify: `Sources/Tools/SelfTest.swift`

**Interfaces:**
- Consumes: Task 1 的类型。
- Produces: 菜单项 `Glide <version>`（禁用）与 `检查更新…`；`checkForUpdates` 动作；自动检查入口。

- [ ] **Step 1: 写失败测试**：菜单含版本项与检查更新项、版本项禁用、顺序稳定。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现菜单、异步检查、三种结果弹窗与节流调用。**
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: 提交** `feat(update): 菜单版本与检查更新`。

### Task 3: 构建、自测与文档

**Files:**
- Modify: `README.md`（仅在需要时补更新说明）
- Modify: `Info.plist`（不 bump）

- [ ] **Step 1: `./build.sh`** 通过。
- [ ] **Step 2: `.build/GlideSelfTest --self-test`** 全绿。
- [ ] **Step 3: 核实 Homebrew**：比较 cask `version`/`sha256` 与 release v1.3 zip；不改 tap。
- [ ] **Step 4: 推送分支并开 PR**，正文含逐条验收证据与「需人工验收」。
- [ ] **Step 5: 查看 PR 检查/review，修正后回报。**

## 自审记录

- 规格覆盖：版本展示（Task 2）、手动检查（2）、自动 24h 节流（1/2）、失败分支（1/2）、测试（1/2）、构建与 Homebrew 证据（3）。
- 类型一致：`UpdateOutcome` 仅 Task 1 定义，Task 2 消费；`AppVersion` 只读 bundle。
- 已知人工项：真实菜单/弹窗手感、点「打开发布页」、真机断网表现。
