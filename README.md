# agy-statusline

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Python 3.8+](https://img.shields.io/badge/Python-3.8%2B-3776AB.svg?logo=python&logoColor=white)](https://www.python.org/)
[![Platform](https://img.shields.io/badge/Platform-macOS%20%7C%20Linux%20%7C%20Windows-000000.svg)](https://antigravity.google/docs/cli/statusline)

**Google Antigravity CLI (`agy`) 零虚标实时上下文监控状态栏** —— 直接从本地会话 SQLite 库实时解码服务端下发的真实压缩阈值（`CheckpointConfig.max_context_tokens`），追踪后台自动压缩次数与历史峰值，0 外部依赖。

> **Zero-inflation, real-time LLM context & compaction status line for Google Antigravity CLI (`agy`).**  
> Dynamically decodes the authoritative server-pushed `CheckpointConfig.max_context_tokens` from local SQLite Protobuf records instead of displaying inflated theoretical `1.0M` limits, and tracks silent background `CHECKPOINT` compactions with `< 0.5ms` incremental I/O.

---

## 为什么需要它？(Why?)

在 Antigravity CLI (`agy`) 中，官方 `/context` 面板和 `statusLine` JSON 接口汇报的 `context_window_size` 始终是**大模型底层的物理上限（例如 `1.0M` / `1,048,576` Tokens）**。

但在真实运行中，Antigravity 服务端编排层（`CascadeConfig.CheckpointConfig`）会在远低于 `1.0M` 的阈值（例如 `256K` 或 `512K`）直接触发自动 `CHECKPOINT` 压缩，把上下文瞬间折叠回 `~20K`：
1. **百分比虚标**：明明距离 `512K` 自动压缩线已经用了 `80%`，官方按 `1.0M` 算却只显示 `40%`。
2. **后台静默压缩无感知**：长任务自主执行过程中撞线压缩回 `24K` 后，从界面上完全看不出该窗口是否已经触发过自动压缩、峰值跑到了多少。

`agy-statusline` 解决了这些核心痛点：
- **多窗口并行防混淆（黄底深色字项目胶囊 + 简短会话任务摘要）**：在状态栏最左侧以反色高亮黄底深色字胶囊展示当前项目名（即使所有终端都在 `~` 主目录直接启动 `agy`，也能通过 `transcript.jsonl` 增量路径追踪自动识别并跟随当前活跃项目），胶囊右侧紧跟暖黄色简短会话任务摘要（自动从活跃步骤与用户指令提取核心业务主题，同一项目开多个终端改不同功能也一眼分清；支持 `AGY_PROJECT` / `AGY_TASK` 手动覆盖，或 `AGY_STATUSLINE_PROJECT=0` / `AGY_STATUSLINE_TASK=0` 关闭）。
- **100% 官方下发真实分母（零写死、自动随服务端升级）**：直接以只读模式解析 `~/.gemini/antigravity-cli/conversations/<id>.db` 中服务端每轮下发的 Protobuf 字段（`gen_metadata` `f1.f9.f10.f4` 与 `executor_metadata` `f10.f2.f5`）。服务端昨天给 `256K` 就显示 `/256K`，今天升到 `512K` 就自动显示 `/512K`，未来开放 `900K` 或 `1.0M` 时第 1 轮对话落库即自动同步。
- **静默压缩次数与历史峰值追踪**：按字节偏移增量扫描 `transcript.jsonl`（命中缓存 `< 0.5ms`），一旦会话发生过 `CHECKPOINT` 压缩，自动常驻显示 `压缩×N(峰XXXK)`。
- **左监控右模型、克制同色系灰白渐变**：默认设置 `"stack_with_default": false`，去除无用的进度横线、刺眼红色与执行模式标签；左侧采用 ` · ` 聚合全部上下文监控指标（低占比时百分比与 `上下文` 同为低调暗灰，随占比升高在同色系内渐变为柔和银灰 → 清晰亮白），右侧靠边静默展示当前模型名称（保证至少 `8` 列呼吸间距，窄屏自动渐进折叠绝不换行）。
- **零外部依赖**：纯 Python 3 标准库实现，支持 24-bit TrueColor 连续渐变并自动兼容 `NO_COLOR`。

---

## 显示效果 (Preview)

**日常活跃会话（最左侧黄底深色字项目胶囊 + 暖黄色简短任务摘要）：**
```text
 CloudDesk  实现本地存储与缓存… · 上下文 40.3% (206.1K/512K) · 缓存 97%            Gemini 4 Carbon (High)
```

**经历过后台自动压缩的超长会话：**
```text
 DDremote  同步更新B14与B15… · 上下文 43.4% (222.3K/512K) · 压缩×12 · 缓存 99%       Gemini 4 Carbon
```

**临近服务端自动压缩线（`>= 85%`）：**
```text
 TermYes  终端窗口自动平铺 · 上下文 93.8% (480.2K/512K) · 缓存 99% · 即将触发压缩     Gemini 4 Carbon
```

---

## 快速安装 (Quick Start)

### macOS / Linux

一行命令自动安装并写入 `~/.gemini/antigravity-cli/settings.json`（首次安装会自动备份原配置为 `settings.json.bak_statusline`，不改动任何已有权限或模型配置）：

```bash
curl -fsSL https://raw.githubusercontent.com/zzusec/agy-statusline/main/install.sh | bash
```

或者克隆仓库安装：

```bash
git clone https://github.com/zzusec/agy-statusline.git
cd agy-statusline
./install.sh
```

### Windows (PowerShell)

```powershell
irm https://raw.githubusercontent.com/zzusec/agy-statusline/main/install.ps1 | iex
```

---

## 立即生效与日常命令 (Usage)

- **新开的 `agy` 终端会话**：安装完成后直接运行 `agy` 自动生效。
- **当前已经打开的 `agy` 窗口**：若此前已启用 `statusline.sh`，更新脚本后下一轮刷新即自动生效；首次安装可在输入框执行一次热加载：
  ```text
  /statusline ~/.gemini/antigravity-cli/statusline.sh
  ```
- **临时开关状态栏**：在 `agy` 内输入 `/statusline off` 或 `/statusline on`。

---

## 卸载 (Uninstall)

```bash
curl -fsSL https://raw.githubusercontent.com/zzusec/agy-statusline/main/uninstall.sh | bash
```

---

## 工作原理简述 (How It Works)

1. **实时读取服务端下发阈值**：
   通过 SQLite URI 只读模式（`?mode=ro`）读取当前会话库 `~/.gemini/antigravity-cli/conversations/<conversation_id>.db`（通过 `.db` 与 `.db-wal` 文件长度签名缓存，无新增写入时 0 SQLite 开销）：
   - 优先解析最新一轮 `gen_metadata` 的 Protobuf 路径 `f1.f9.f10.f4`；
   - 兜底解析 `executor_metadata` 中 `CascadeConfig.CheckpointConfig.max_context_tokens`（路径 `f10.f2.f5`）。
2. **增量字节流轨迹统计**：
   对 `transcript.jsonl` 记录 `(inode, byte_offset)` 增量游标，每次仅解析文件末尾新追加的几百字节，统计 `type == "CHECKPOINT"` 压缩次数、历史最高单轮上下文峰值及 `/resume` 恢复会话时的上一轮缓存命中率。

---

## License

[MIT License](LICENSE)
