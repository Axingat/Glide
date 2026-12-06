# Glide README 精简（issue #5）实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 把 264 行、混有构建/源码/物理参数/自测/诊断的 README 收敛为面向使用者的核心说明；开发细节搬到 `docs/DEVELOPMENT.md`，信息不丢。

**Architecture:** 纯文档改动。README 只保留定位、安装、核心用法、辅助功能权限、已知坑、License 与平台限制；其余章节整体迁入 `docs/DEVELOPMENT.md` 并保持原意。安装命令以当前 release `1.2` 与 cask `glide-scroll 1.2` 为准。

**Tech Stack:** Markdown。无代码、无构建、无 TDD。

**Issue:** Axingat/Glide#5《readme精简》——「简化readme,只提供核心的说明」；主人评论「执行」。

## Global Constraints

- 只改 `README.md`，允许新增 `docs/` 下文档；不动源码、`build.sh`/`dist.sh`、`Info.plist`、release/tap。
- 不新增未经核实的功能描述；不丢 MIT、macOS 13+、arm64-only。
- README 中安装命令必须与 release 1.2 一致：`Glide-1.2.zip`、cask `glide-scroll` 1.2。
- 所有相对链接必须指向真实存在的文件。
- 目标：README ≤ 120 行（实测目标 90–110 行）；`docs/DEVELOPMENT.md` 承接全部开发细节。
- 不 push、不开 PR、不合并；分支 `docs/readme-issue-5`，单个提交 `docs(readme): issue #5 精简 README`。

## README 保留 / 删除 / 搬迁

**保留并改写（使用者语言，不写物理参数）**

| 章节 | 内容 |
| --- | --- |
| 标题 + 一句话定位 | 按住可配置按键拖动 = 触控板式双轴滚动，松手带惯性 |
| 核心特性 | 2D 平移 + 惯性、复制/粘贴组合键、缩放、触发键可配、普通滚轮不处理 |
| 安装 | Homebrew 单条命令；手动安装（release zip + 辅助功能授权） |
| 核心用法 | 按住拖动/松手惯性、短按重放、复制/粘贴组合键、右键+滚轮缩放、触发键菜单 |
| 辅助功能权限 | 授权步骤 + 未授权时的表现 |
| 已知坑 | 未公证/quarantine、ad-hoc 重建后授权失效、右键作触发键、自然滚动全局生效、私有捏合失效切 ⌘+滚轮、普通滚轮原样放行、其它改写鼠标的工具冲突、合成事件兼容性 |
| License / 平台 | MIT、macOS 13+、arm64-only |

**删除或迁入 `docs/DEVELOPMENT.md`**

| 原章节 | 去向 |
| --- | --- |
| 构建与运行（`./build.sh`、自检二进制、产物校验） | DEVELOPMENT「构建与运行」 |
| 源码目录 | DEVELOPMENT「源码目录」 |
| `--self-test` / `--pan-harness` 细节 | DEVELOPMENT「自检与复现台」 |
| `--probe`（AX 目标探测） | DEVELOPMENT「自检与复现台」 |
| 诊断日志（`--debug-pan` / `--debug-zoom`） | DEVELOPMENT「诊断日志」 |
| 物理模型与内部参数（8ms、48pt、96pt、rate、阈值、定点） | DEVELOPMENT「实现与物理参数」 |
| 轴策略、事件写序、缓存/预热等实现说明 | DEVELOPMENT「实现与物理参数」 |
| 菜单完整树、速度档位、设置迁移、bundle id 备注 | DEVELOPMENT「菜单与设置」 |
| 触发键实现细节（捕获窗口按键命名/持久化） | DEVELOPMENT「触发键与组合键实现」 |
| 复制/粘贴实现细节（250ms/4pt、AX 预检、徽标） | DEVELOPMENT「触发键与组合键实现」 |
| 缩放实现细节（捏合事件、步长、8ms 逼近） | DEVELOPMENT「触发键与组合键实现」 |
| 真鼠标试法清单 | DEVELOPMENT「人工验收清单」 |
| 明确不做 | 合并进 README 已知坑/DEVELOPMENT，保留原文于 DEVELOPMENT |

## Tasks

### Task 1: 新增 `docs/DEVELOPMENT.md` 承接开发细节

**Files:**
- Create: `docs/DEVELOPMENT.md`

- [ ] 按上表迁入原 README 的构建、源码、自测/复现台、诊断、物理参数、菜单/设置、实现细节、人工验收清单、明确不做；保留命令原文与数值。
- [ ] 顶部说明：面向贡献者/维护者，普通用户看 `../README.md`。
- [ ] 校验相对链接（`../LICENSE`、`../README.md`）真实存在。

### Task 2: 重写 README

**Files:**
- Modify: `README.md`（264 行 → ≤120 行）

- [ ] 写入保留章节；特性与坑用使用者语言，不出现 rate/阈值/48pt/8ms 等内部参数。
- [ ] 安装命令逐字对齐 release 1.2 与 cask caveats。
- [ ] 链接：`LICENSE`、`https://github.com/Axingat/Glide/releases/latest`、`docs/DEVELOPMENT.md`、tap 仓库。
- [ ] 保留 MIT、macOS 13+、arm64-only。

### Task 3: 自查与提交

- [ ] `wc -l README.md` ≤ 120。
- [ ] 逐条核对安装命令：release `v1.2` 有 `Glide-1.2.zip`；`brew info --cask axingat/glide/glide-scroll` 为 1.2、macOS ≥13；`brew trust` 在当前 Homebrew 7 存在。
- [ ] 相对链接存在性检查；README 中不残留内部参数关键词。
- [ ] 信息覆盖检查：安装、权限、核心交互三类均在 README。
- [ ] 提交 `docs(readme): issue #5 精简 README`；不 push。

## 自审记录

- 覆盖 issue：#5 只要求精简 README；本计划只动文档。
- 信息不丢：删除章节均有 DEVELOPMENT 对应小节；数值/命令原文保留。
- 风险：README 过度删减会让使用者找不到诊断入口 → 在 README 末尾给 `docs/DEVELOPMENT.md` 链接，但不展开开发细节。
- 待人工验收：真机按 README 的 Homebrew / 手动安装走一遍，确认权限步骤与组合键描述符合实际手感。
