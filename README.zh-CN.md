<p align="center"><img src="junclaw.png" alt="Junclaw" width="200" /></p>

<h1 align="center">Junclaw</h1>

<p align="center">静态 Zig AI 助手运行时，agent 引擎、渠道、记忆与浏览器镜像均可插拔。</p>

<p align="center">
  <a href="https://github.com/wray-lee/junclaw/actions/workflows/ci.yml"><img src="https://github.com/wray-lee/junclaw/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/wray-lee/junclaw/releases/latest"><img src="https://img.shields.io/github/v/release/wray-lee/junclaw?label=release" alt="发布" /></a>
  <a href="docs/zh/README.md"><img src="https://img.shields.io/badge/docs-junclaw-informational" alt="文档" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="许可证: MIT" /></a>
</p>

<p align="center"><a href="README.md">English</a> | 简体中文</p>

<p align="center">
  <a href="#快速开始">快速开始</a> ·
  <a href="#架构">架构</a> ·
  <a href="#agent-引擎">Agent 引擎</a> ·
  <a href="#镜像变体">镜像变体</a> ·
  <a href="#文档">文档</a> ·
  <a href="#安全">安全</a>
</p>

<p align="center">~6 MB 静态二进制 (linux-x86_64) · 9,000+ 测试 · 50+ provider · 20+ 渠道 · Zig 0.16.0</p>

## 为什么选择 Junclaw

Junclaw 只交付一个静态二进制，除 libc 外没有其他运行时依赖。v1.1.2 的 `junclaw-linux-x86_64.bin` 发布资产为 6.08 MB。容器实测中，Junclaw 空闲约占 2-3 MB RSS，单轮 dsh 峰值约 288 MB。Junclaw 无需启动解释器或框架层，启动时间为毫秒级。

Junclaw 的每个核心子系统都位于 vtable 接口之后，运营者通过改配置即可换实现，不必改调用点。Junclaw 在同一个 harness 端口后组合了多个 agent 引擎，提供了 Firefox WebDriver 与 Lightpanda 浏览器镜像变体，并保持配置与环境变量同上游 `nullclaw` 部署兼容。

完整基准数据见 [docs/zh/architecture.md](docs/zh/architecture.md#基准快照)。

## 核心特性

| 领域 | Junclaw 的内容 |
|---|---|
| 二进制与体积 | linux-x86_64 上约 6 MB 的单一静态二进制，空闲 RSS 数 MB，毫秒级启动。 |
| Agent 引擎 | 一个端口后有四个引擎: `dsh`（默认）、`native`、`dsh-sidecar` 和可选的 `freehand`，并有 `/harness` 运行时热切换命令。 |
| Provider | 50+ 个 provider，含 OpenAI-compatible 自定义端点，任何兼容 API 都可以配置为 provider。 |
| 渠道 | 20+ 渠道，含 CLI、Telegram、Discord、Slack、Signal、Matrix、WhatsApp、Web 与 webhook 传输。 |
| Memory | 10 个 memory 引擎，SQLite FTS5 关键词检索与向量检索走同一条混合检索路径。 |
| 工具与浏览器 | 35+ 工具、MCP 支持、Firefox ESR WebDriver `browser` 工具，以及专用镜像中经 MCP 接入的 Lightpanda 1.0.7。 |
| 安全 | 6 位一次性配对码，Landlock、Firejail、Bubblewrap 与 Docker 沙箱后端，ChaCha20-Poly1305 密钥加密，浏览器流量走 SSRF 过滤代理。 |
| 可移植性 | Linux、macOS、Windows、Android、RISC-V 与 WASM 构建来自同一份代码。 |

## 快速开始

### 发布二进制

从[最新发布](https://github.com/wray-lee/junclaw/releases/latest)下载对应平台的发布二进制，安装为 `/usr/local/bin/junclaw`，执行 `junclaw --version` 验证安装。

Linux x86_64:

```bash
curl -fsSL -o /tmp/junclaw https://github.com/wray-lee/junclaw/releases/latest/download/junclaw-linux-x86_64.bin
chmod +x /tmp/junclaw && sudo mv /tmp/junclaw /usr/local/bin/junclaw
junclaw --version
```

macOS aarch64 (Apple Silicon):

```bash
curl -fsSL -o /tmp/junclaw https://github.com/wray-lee/junclaw/releases/latest/download/junclaw-macos-aarch64.bin
chmod +x /tmp/junclaw && sudo mv /tmp/junclaw /usr/local/bin/junclaw
junclaw --version
```

Windows: 从发布页面下载 `junclaw-windows-x86_64.zip`，解压后运行包内的 `junclaw` 可执行文件。

[安装指南](docs/zh/installation.md#方式一使用二进制文件)列出了全部平台资产。Homebrew 不提供 Junclaw: `nullclaw` formula 安装的是上游 nullclaw，不是 Junclaw。

### Docker 容器

全部已发布镜像仅支持 `linux/amd64`，发布于 `ghcr.io/wray-lee/junclaw`。数据保存在 `/nullclaw-data` 目录（`/junclaw-data` 为别名），镜像保留 `/usr/local/bin/nullclaw` symlink 以兼容旧部署。如果之前使用旧卷名 `nullclaw-data`，见[数据卷迁移](docs/zh/installation.md#从-nullclaw-data-数据卷迁移)。

```bash
docker pull ghcr.io/wray-lee/junclaw:v1.1.2
docker run --rm -it -v junclaw-data:/nullclaw-data ghcr.io/wray-lee/junclaw:v1.1.2 status
docker run --rm -it -p 127.0.0.1:3000:3000 -v junclaw-data:/nullclaw-data ghcr.io/wray-lee/junclaw:v1.1.2
```

[安装指南](docs/zh/installation.md)说明了 Docker Compose 与 Makefile 用法。

### 从源码构建

构建必须使用 **Zig 0.16.0**。如果 `zig version` 没有输出 `0.16.0`，请先按 [Zig 安装指南](docs/zh/zig-installation.md)安装。

```bash
git clone https://github.com/wray-lee/junclaw.git
cd junclaw
zig build -Doptimize=ReleaseSmall
zig build -Doptimize=ReleaseSmall -Dharness_dsh=true
zig build test --summary all
```

默认构建产物为 `zig-out/bin/junclaw`。`-Dharness_dsh=true` 构建增加 `dsh-sidecar` 引擎，运行时需要 Node。

### 首次运行

我们用 onboarding 命令建最小配置，然后发第一条消息:

```bash
junclaw onboard --api-key test-key --provider openrouter
junclaw onboard --interactive
junclaw agent -m "Hello"
junclaw gateway
junclaw status
junclaw doctor
```

[命令参考](docs/zh/commands.md)记录了全部命令、OpenClaw 迁移流程，以及 `<= 1.1.0` 构建的升级说明。

## 架构

渠道把消息送入 gateway，gateway 把消息送入 agent 与 harness 端口，该端口再调用 provider、memory、工具与安全策略层。

```mermaid
flowchart LR
    A["渠道: CLI、Telegram、Discord、Slack、Web、20+"]
    B["Gateway: HTTP、配对、webhook、A2A"]
    C["Agent 与 harness 端口: dsh、native、dsh-sidecar、freehand"]
    D["Provider: 50+ LLM API"]
    E["Memory: SQLite FTS5 与向量、10 引擎"]
    F["工具: 35+ 工具、MCP、浏览器"]
    G["安全: 策略、沙箱、密钥"]
    A --> B
    B --> C
    C --> D
    C --> E
    C --> F
    C --> G
```

每个子系统都是 vtable 接口。Junclaw 按这些接口实现了渠道、provider、工具、memory 后端、隧道、沙箱、Observer 与运行时，运营者通过配置替换实现。[架构指南](docs/zh/architecture.md)列出了完整子系统表、Memory 栈与 Edge MVP WASM 模式。[开发指南](docs/zh/development.md)说明了源码布局、项目统计、渠道链路覆盖与版本规范。

## Agent 引擎

`agent.harness` 设置决定哪一个引擎运行每一轮对话。

| 取值 | 引擎 |
|---|---|
| `dsh` | 默认引擎。进程内 Zig 移植的 dsh agent loop，对齐 `dsh-v0.2.3-alpha.4`，含 JSONL 会话日志、压缩、审批、流式输出与 reasoning 显示。`dsh-native` 为别名。 |
| `native` | 上游原 agent loop，未改动。写 `"harness": "native"` 可切回。 |
| `dsh-sidecar` | 同一端口后以 Node 子进程运行的上游 dsh 程序。需要 `-Dharness_dsh=true` 构建与 `full-dsh` 镜像，钉版 `0.2.1-rc.2`。 |
| `freehand` | 改编自 Microsoft FreeHand 的引擎，最小 prompt，只有一个受策略治理的 `bash` 工具。Windows 不可用。 |

运行时用 `/harness [<name>|status]` 在当前进程内热切换引擎，并把新值写回配置。从旧分叉构建升级时，旧值 `"harness": "dsh"` 若指 sidecar，必须改写为 `"dsh-sidecar"`。[配置指南](docs/zh/configuration.md#agentharness)记录了全部引擎选项。

## 镜像变体

Junclaw 的全部变体都发布在 `ghcr.io/wray-lee/junclaw` 下且仅为 `linux/amd64`。`.github/workflows/image.yml`、`.github/workflows/image-full-dsh.yml` 与 `Dockerfile` 共同定义了下表中的 tag。

| Tag | 内容 |
|---|---|
| `latest`、`v1.1.2`、`main-<sha>` | Alpine 精简镜像，含发布二进制与进程内 `dsh` 引擎。 |
| `main-lightpanda`、`main-lightpanda-<sha>`、`v1.1.2-lightpanda` | Debian 镜像，增加经 MCP 接入的 Lightpanda 1.0.7。 |
| `main-browser`、`main-browser-<sha>`、`v1.1.2-browser` | Debian 镜像，增加 Firefox ESR 与 geckodriver，供 W3C WebDriver `browser` 工具使用。 |
| `full-dsh`、`full-dsh-v1.1.2`、`full-dsh-main-<sha>` | Node 26 镜像，增加 `dsh-sidecar` 引擎。推送 `full-dsh-v*` tag 或手动运行 `image-full-dsh` workflow 构建该变体。 |
| `full-dsh-browser`、`full-dsh-browser-<sha>`、`v1.1.2-full-dsh-browser` | `full-dsh` 镜像加 Firefox ESR 与 geckodriver。 |

[浏览器指南](docs/zh/browser.md)说明浏览器后端，[安装指南](docs/zh/installation.md)说明镜像选择与本地构建。

## 配置

最小可运行的 `~/.junclaw/config.json` 需要一个 provider 条目、一个默认模型和一个引擎选择:

```json
{
  "models": {
    "providers": {
      "openrouter": { "api_key": "test-key" }
    }
  },
  "agents": {
    "defaults": {
      "model": { "primary": "openrouter/anthropic/claude-sonnet-4" }
    }
  },
  "agent": { "harness": "dsh" }
}
```

Junclaw 优先读取 `~/.junclaw`。当该目录不存在时，Junclaw 读取已有的 `~/.nullclaw` 目录，不迁移也不删除。`JUNCLAW_*` 环境变量优先于 `NULLCLAW_*`，后者作为 fallback 保留。配置格式采用 OpenClaw 兼容的 snake_case 布局。

[配置指南](docs/zh/configuration.md)记录了全部 provider、Vertex AI、WebChannel Relay、Web Search 与 Shell Access、多账号路由。[Gateway API 指南](docs/zh/gateway-api.md)记录了 gateway 接口、A2A v0.3.0 与媒体转写。

## 文档

| 页面 | 英文 | 中文 |
|---|---|---|
| 总览 | [docs/en/README.md](docs/en/README.md) | [docs/zh/README.md](docs/zh/README.md) |
| 新手指南 | [docs/en/beginners-guide.md](docs/en/beginners-guide.md) | [docs/zh/beginners-guide.md](docs/zh/beginners-guide.md) |
| 安装 | [docs/en/installation.md](docs/en/installation.md) | [docs/zh/installation.md](docs/zh/installation.md) |
| Zig 安装 | [docs/en/zig-installation.md](docs/en/zig-installation.md) | [docs/zh/zig-installation.md](docs/zh/zig-installation.md) |
| 配置 | [docs/en/configuration.md](docs/en/configuration.md) | [docs/zh/configuration.md](docs/zh/configuration.md) |
| 命令 | [docs/en/commands.md](docs/en/commands.md) | [docs/zh/commands.md](docs/zh/commands.md) |
| 使用与运维 | [docs/en/usage.md](docs/en/usage.md) | [docs/zh/usage.md](docs/zh/usage.md) |
| 浏览器自动化 | [docs/en/browser.md](docs/en/browser.md) | [docs/zh/browser.md](docs/zh/browser.md) |
| 架构 | [docs/en/architecture.md](docs/en/architecture.md) | [docs/zh/architecture.md](docs/zh/architecture.md) |
| 安全 | [docs/en/security.md](docs/en/security.md) | [docs/zh/security.md](docs/zh/security.md) |
| Gateway API | [docs/en/gateway-api.md](docs/en/gateway-api.md) | [docs/zh/gateway-api.md](docs/zh/gateway-api.md) |
| MCP | [docs/en/mcp.md](docs/en/mcp.md) | [docs/zh/mcp.md](docs/zh/mcp.md) |
| 子 Agent | [docs/en/subagents.md](docs/en/subagents.md) | [docs/zh/subagents.md](docs/zh/subagents.md) |
| 语音 | [docs/en/voice.md](docs/en/voice.md) | [docs/zh/voice.md](docs/zh/voice.md) |
| 硬件 | [docs/en/hardware.md](docs/en/hardware.md) | [docs/zh/hardware.md](docs/zh/hardware.md) |
| Android 桥接 | [docs/en/android.md](docs/en/android.md) | [docs/zh/android.md](docs/zh/android.md) |
| Termux | [docs/en/termux.md](docs/en/termux.md) | [docs/zh/termux.md](docs/zh/termux.md) |
| 外部渠道插件 | [docs/en/external-channels.md](docs/en/external-channels.md) | [docs/zh/external-channels.md](docs/zh/external-channels.md) |
| 开发指南 | [docs/en/development.md](docs/en/development.md) | [docs/zh/development.md](docs/zh/development.md) |

项目文档: [CONTRIBUTING.md](CONTRIBUTING.md)、[SECURITY.md](SECURITY.md)、[SIGNAL.md](SIGNAL.md)。

## 安全

Junclaw 默认强制八项控制:

| 控制 | 行为 |
|---|---|
| 默认回环绑定 | gateway 默认绑定 `127.0.0.1`，没有隧道或明确 opt-in 时拒绝公网绑定。 |
| 配对 | gateway 签发 6 位一次性配对码，客户端用它换 bearer token。 |
| 工作区范围 | `workspace_only` 默认把文件访问限制在工作区内。 |
| 隧道强制 | 公网绑定必须有活跃隧道 (Cloudflare、Tailscale、ngrok 或自定义二进制)。 |
| 沙箱后端 | 运行时选择 Landlock、Firejail、Bubblewrap 或 Docker 隔离。 |
| 密钥加密 | Junclaw 用本地密钥文件以 ChaCha20-Poly1305 加密已存储的 API key。 |
| 资源限制 | 内存、CPU、磁盘与子进程上限均可配置。 |
| 审计日志 | Junclaw 记录带签名事件轨迹的审计日志，保留期可配置。 |

渠道白名单默认拒绝: 空白名单拒绝全部入站消息，`"*"` 为明确 opt-in 的全放行，其他取值按精确匹配。原文细节见[安全指南](docs/zh/security.md)，其中含 Nostr 配置。[SECURITY.md](SECURITY.md)说明如何报告漏洞。

## 参与贡献

我们接受按 vtable 扩展点提交的实现:

- `Provider` 实现放 `src/providers/`。
- `Channel` 实现放 `src/channels/`。
- `Tool` 实现放 `src/tools/`。
- `Memory` 后端放 `src/memory/`。
- `Tunnel` 实现放 `src/tunnel.zig`。
- `Sandbox` 后端放 `src/security/`。
- `Peripheral` 实现放 `src/peripherals.zig`。
- `Skill` 包放 `~/.junclaw/workspace/skills/`。

Junclaw 的改动请向 [wray-lee/junclaw](https://github.com/wray-lee/junclaw) 提 PR。我们在 [nullclaw/nullclaw#1066](https://github.com/nullclaw/nullclaw/issues/1066) 追踪上游 PR。[CONTRIBUTING.md](CONTRIBUTING.md)列出了验证命令，[开发指南](docs/zh/development.md)说明源码布局与版本规范。

## 分叉说明

`junclaw` 是 [nullclaw/nullclaw](https://github.com/nullclaw/nullclaw) 的个人硬分叉，由 [wray-lee](https://github.com/wray-lee) 维护。我们通过 merge 同步上游，不做 rebase。

二进制现名为 `junclaw`，配置目录为 `~/.junclaw`，环境变量前缀为 `JUNCLAW_*`。Junclaw 有意保留向后兼容: Docker 镜像保留 `/usr/local/bin/nullclaw` symlink 与 `/nullclaw-data` 路径，`/junclaw-data` 为别名；已有的 `~/.nullclaw` 目录与 `NULLCLAW_*` 环境变量仍作为 fallback 工作；旧 `nullclaw` 服务单元仍可识别与卸载。上游生态保持独立: [nullhub](https://github.com/nullclaw/nullhub) 安装上游 nullclaw，Homebrew 的 `nullclaw` formula 同样只安装上游 nullclaw。

Junclaw 是纯开源软件，无代币、无加密货币、无任何金融工具。

## 许可证

代码遵循 MIT 许可证，见 [LICENSE](LICENSE)，并保留上游版权声明。

`junclaw.png` 是 AI 生成的同人图，描绘东方 Project 角色纯狐（Junko）。东方 Project 版权归 Team Shanghai Alice 所有。该图标仅限非商业使用，不授权商业用途。
