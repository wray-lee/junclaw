# 开发指南

本页面向贡献者，目标是让你能用最短路径搭好环境、改完文档或代码、跑完校验并提交 PR。

## 页面导航

- 这页适合谁：准备改代码、文档、测试，或者想提交 PR 的贡献者。
- 看完去哪里：理解模块边界看 [架构总览](./architecture.md)；查 CLI 行为和示例看 [命令参考](./commands.md)；确认提交流程看 [贡献指南](../../CONTRIBUTING.md)。
- 如果你是从某页来的：从 [README](./README.md) 来，这页就是贡献路径的下一站；从 [命令参考](./commands.md) 来，适合继续补本地构建、测试和提交前校验；从 `AGENTS.md` 来，可把本页当作具体落地流程。

## 开发前先确认

- 本项目开发与测试固定在 **Zig 0.16.0**。如果需要在 Debian 上安装 Zig，请看 [Zig 安装指南](./zig-installation.md)。
- 修改代码前，先读 `AGENTS.md`。
- 如需理解工程背景、模块边界、测试与构建约束，可继续读 `CLAUDE.md`。
- 如果你使用仓库里的 flake，则 `nix build` 和 `nix develop` 都固定为 **Zig 0.16.0**。

先确认本机 Zig 版本：

```bash
zig version
```

## 本地构建与测试

```bash
zig build
zig build -Doptimize=ReleaseSmall
zig build test --summary all
```

建议在提交前至少执行：

```bash
zig build test --summary all
```

## 常用构建参数

```bash
zig build -Dchannels=telegram,cli
zig build -Dengines=base,sqlite
zig build -Dtarget=x86_64-linux-musl
zig build -Dversion=2026.3.1
```

说明：

- `channels`：裁剪编译进制中的渠道实现。
- `engines`：裁剪 memory engine。
- `target`：交叉编译目标。
- `version`：覆盖嵌入版本字符串（默认是 `dev`；release workflow 会注入 git tag）。

## 推荐工作流

1. 先阅读相关模块与相邻测试。
2. 只做一个关注点的改动，不把功能、重构、杂项修复混在一起。
3. 改完立刻补文档或测试，不要留到最后一起补。
4. 提交前跑校验，确认没有把 README、命令、配置示例写错。

## 文档同步要求

如果你的改动会影响用户、运维、贡献者，最好在同一个 PR 里同步文档：

- 根落地页：`README.md`
- 英文文档：`docs/en/`
- 中文文档：`docs/zh/`
- 安全披露：`SECURITY.md`
- 专题部署：`SIGNAL.md`
- 贡献流程：`CONTRIBUTING.md`

文档更新时建议遵循：

- 让命令示例可以直接复制执行。
- README 只做 landing page，细节尽量放到 `docs/`。
- 命令、flags、配置字段必须以 `src/main.zig` 和当前配置结构为准。
- 若改动同时影响中英文用户，尽量同步更新 `docs/en/` 与 `docs/zh/`。

## Git Hooks

仓库自带 hooks，建议 clone 后立刻启用：

```bash
git config core.hooksPath .githooks
```

其中：

- `pre-commit` 会执行 `zig fmt --check src/`
- `pre-push` 会执行 `zig build test --summary all`

## 提交前校验

### 文档改动

至少执行：

```bash
git diff --check
```

并人工确认链接、文件路径、命令示例可读可用。

### 代码改动

必须执行：

```bash
zig build test --summary all
```

### Release / 构建敏感改动

额外执行：

```bash
zig build -Doptimize=ReleaseSmall
```

## PR 建议

PR 描述至少写清楚：

1. 改了什么
2. 为什么改
3. 跑了什么验证
4. 是否有风险或后续事项

可直接套用：

```text
## Summary
- ...

## Validation
- zig build test --summary all

## Notes
- ...
```

## 代码结构（高频目录）

| 路径 | 说明 |
|---|---|
| `src/main.zig` | CLI 命令路由 |
| `src/config.zig` | 配置加载与环境覆盖 |
| `src/gateway.zig` | 网关与 webhook |
| `src/security/` | 安全与沙箱 |
| `src/providers/` | 模型 provider 实现 |
| `src/channels/` | 消息渠道实现 |
| `src/tools/` | tool 实现 |
| `src/memory/` | memory backend 与检索 |

## 更多入口

- 架构：`docs/zh/architecture.md`
- 命令：`docs/zh/commands.md`
- 贡献流程：`CONTRIBUTING.md`
- 工程协议：`AGENTS.md`

## 源码布局

```
src/
  main.zig              CLI 入口与参数解析
  root.zig              模块层级（公开 API）
  config.zig            JSON 配置加载器 + 30 个子配置结构
  agent.zig             原生 agent 循环、auto-compaction、tool 分发
  harness/              Agent engine 接口层：dsh（默认）、native、dsh-sidecar、freehand
  daemon.zig            带指数退避的 daemon supervisor
  gateway.zig           HTTP gateway（限流、幂等、配对）
  channels/             20+ 渠道实现（telegram、signal、discord、slack、nostr、matrix、whatsapp、line、lark、onebot、mattermost、qq、...）
  providers/            50+ AI provider 集成
  memory/               SQLite backend、embedding、向量检索、hygiene、snapshot
  tools/                35+ tool 实现
  security/             Secret（ChaCha20）、sandbox backend（landlock、firejail、...）
  cron.zig              JSON 持久化的 Cron scheduler
  health.zig            组件健康注册表
  tunnel.zig            Tunnel vtable（cloudflare、ngrok、tailscale、custom）
  peripherals.zig       硬件外设 vtable（serial、Arduino、RPi、Nucleo）
  runtime.zig           Runtime vtable（native、docker、WASM）
  skillforge.zig        Skill 发现（GitHub）、评估与集成
  ...
```

`harness/` 是 agent engine 接口层（port layer），包含四个 engine：`dsh`（进程内默认）、`native`、`dsh-sidecar`、`freehand`。

## 渠道链路测试覆盖

渠道 CJM 覆盖（ingress 解析/过滤、session key 路由、账号传播、bus handoff）由以下文件的测试验证：

- `src/channel_manager.zig`（运行时渠道注册/启动语义 + listener mode 接线）
- `src/config.zig`（OpenClaw 兼容的 `channels.*.accounts` 解析、多账号选择/排序、alias）
- `src/gateway.zig`（来自 webhook payload 的 Telegram/WhatsApp/LINE/Lark 路由 session key）
- `src/daemon.zig`（gateway 循环中 Discord/QQ/OneBot/Mattermost/MaixCam 的 inbound 路由解析）
- `src/channels/discord.zig`、`src/channels/mattermost.zig`、`src/channels/qq.zig`、`src/channels/onebot.zig`、`src/channels/signal.zig`、`src/channels/line.zig`、`src/channels/whatsapp.zig`（各渠道 inbound/outbound 契约）

## 项目统计

```
语言：        Zig 0.16.0
源文件：      ~370
测试：        9,000+
二进制：      ~6 MB（ReleaseSmall，含 dsh engine）
RSS：         空闲 ~2-3 MB；dsh 单轮峰值 ~288 MB
```

## 版本规范

junclaw 发布使用 **semver**（`vMAJOR.MINOR.PATCH`），最新 `v1.1.2`（2026-10-28，见 [Releases](https://github.com/wray-lee/junclaw/releases)）。版本记录在 `build.zig.zon`。

- **Tag 格式：** `vX.Y.Z`（如 `v1.1.2`）
- **发布二进制的内置版本来自 git tag**（`v...` -> `junclaw --version`）
- **非发布构建默认 `dev`**，可用 `zig build -Dversion=...` 覆盖
- **1.x：** minor 版本之间 config 与 CLI 仍可能变化；fork 专属功能记录在 [CHANGELOG.md](../../CHANGELOG.md)
- **`junclaw --version`** 输出当前版本

上游 nullclaw 使用 CalVer（`YYYY.M.D`，如 `v2026.2.20`）；上游 tag 不是 junclaw 发布。

## 下一步

- 要开始改代码：先读 [架构总览](./architecture.md)，再回到本页执行构建与测试。
- 要同步文档或核对 CLI：继续看 [命令参考](./commands.md) 和 `src/main.zig`。
- 要准备提交 PR：继续看 [贡献指南](../../CONTRIBUTING.md)，并按本页“提交前校验”执行。

## 相关页面

- [中文文档入口](./README.md)
- [架构总览](./architecture.md)
- [命令参考](./commands.md)
- [贡献指南](../../CONTRIBUTING.md)
