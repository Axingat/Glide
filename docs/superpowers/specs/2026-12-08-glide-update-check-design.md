# Glide 版本显示与更新检测设计（2026-12-08）

## 意图

菜单栏应用目前看不到版本号，也没有任何更新提示。issue #10 要求：在菜单里显示构建产物的版本，并让用户能手动或自动发现 GitHub 上的新 release；Homebrew cask 只需核实已与最新 release 同步，不改 tap。

## 目标

- 菜单中显示 `Glide <CFBundleShortVersionString>`，值来自运行中的 App bundle，不写死。
- 菜单提供「检查更新…」，请求 `releases/latest`；按数字逐段比较 tag 与当前版本：
  - 新版本：提示版本号，并可打开发布页；
  - 相同或更旧：提示「已是最新」；
  - 网络、限流、非 200、JSON 异常：明确失败提示，不崩溃。
- 启动时自动检查，24 小时内最多一次（UserDefaults 记录 last-check）；手动检查不受节流；自动检查只在发现新版本时提示。
- 版本解析/比较、release JSON 解析、24h 节流为纯逻辑并有自测。
- 不 bump 版本、不发 release、不改 `Axingat/homebrew-glide`。

## 非目标

- 不做后台下载、增量更新、自动安装。
- 不做更新通道（beta/stable）选择。
- 不处理 App 沙盒、公证或 Sparkle 类框架。

## 约束

- macOS 13+ / arm64，沿用现有 `Sources/{Core,UI,App,Tools}` 分层。
- 网络请求在后台，完成后回主线程更新菜单与弹窗，不阻塞事件处理。
- 生产构建不包含 `Tools/`；自测二进制覆盖新增纯逻辑。
- GitHub API 必须带 `User-Agent` 与 `Accept: application/vnd.github+json`。

## 方案比较

1. **纯逻辑核心 + 薄 UI（采纳）**：`Sources/Core/Version.swift` 放版本、release 解析、节流、响应评估；`AppDelegate` 只负责菜单、UserDefaults 与 `NSAlert`。可直接自测，网络与 UI 可替换。
2. **全部写在 AppDelegate**：改动集中，但版本比较与失败分支难以脱离 GUI 测试，易回归。
3. **引入 Sparkle**：功能完整，但需要签名、appcast、额外依赖，超出 issue 范围。

## 设计（已定）

### 版本

- `SemanticVersion`：去掉前导 `v`/`V`，按 `.` 拆数字段并逐段比较，缺失段按 0（`1.10 > 1.9`，`1.3 == 1.3.0`）。
- 同数字段时，带 `-` 预发布后缀的版本低于正式版（`1.3-beta < 1.3`）；两个预发布按 semver 标识符规则比较。`+build` 忽略。
- 无法解析的 tag 视为检查失败，不做字符串比较。

### Release 与响应

- `ReleaseInfo` 只取 `tag_name` 与 `html_url`；`html_url` 缺失/非法时回退到 `https://github.com/Axingat/Glide/releases/tag/<tag>`。
- `UpdateChecker.evaluate(data:response:error:currentVersion:)` 是纯函数：网络错误 → `.network`；非 HTTP 响应 → `.invalidResponse`；非 200 → `.badStatus(code)`；JSON/tag 异常 → `.invalidRelease`；成功则返回 `.newer(release)` 或 `.upToDate`。
- 真实请求使用 `URLSession`、10 s 超时、`cachePolicy = .reloadIgnoringLocalCacheData`，completion 固定回主线程。

### 24h 节流

- `UpdateThrottle.shouldCheck(lastCheck:now:)`：无记录 → 检查；距上次 ≥ 24h → 检查；不足 → 跳过；时钟回拨（last 在未来）→ 检查，避免永久卡死。
- `UpdateCheckStore` 使用 `local.glide` UserDefaults 的 `update.lastCheck`，在每次检查**开始**时记录，因此无论成功失败，自动检查都最多 24h 一次。手动检查始终执行，也会刷新该时间。

### 菜单与交互

- 顶层顺序在「恢复默认」之后新增：
  - `检查更新…`（执行中禁用并显示 `检查更新中…`，完成后恢复）；
  - `Glide <version>`（禁用，仅展示）。
- 新版本弹窗：`发现新版本 <tag>`，正文含当前/最新版本，按钮「打开发布页」「稍后」。
- 已最新：仅手动检查弹窗「已是最新版本」。
- 失败：仅手动检查弹窗「检查更新失败」+ 错误原因；自动检查静默（写现有调试日志）。
- 自动检查在 `applicationDidFinishLaunching` 中触发；当前版本无法解析时跳过。

## 验收

- 菜单可见 `Glide 1.3`（来自 bundle）与「检查更新…」。
- `v1.4` / `v1.3` / `v1.2` 分别得到新版本、已最新、已最新。
- 断网、403、非 200、坏 JSON 均返回明确错误，主线程不阻塞。
- 自测覆盖版本比较、release 解析、响应评估、24h 节流、菜单项与 Info.plist 读取。
- 真机菜单手感、弹窗与打开链接由主人验收。
- Homebrew：PR 中记录 cask `version`/`sha256` 与 release v1.3 zip sha256 的比对结果，不改 tap。
