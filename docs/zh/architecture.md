# 架构总览

Junclaw 采用 vtable 可插拔架构。多数能力通过接口实现并在工厂注册，不需要改核心调用链。

## 页面导航

- 这页适合谁：想理解 Junclaw 模块边界、扩展点和实现取舍的开发者与维护者。
- 看完去哪里：准备改代码看 [开发指南](./development.md)；要对照运行时配置看 [配置指南](./configuration.md)；涉及高风险边界看 [安全机制](./security.md)。
- 如果你是从某页来的：从 [README](./README.md) 来，这页提供整体脑图；从 [开发指南](./development.md) 来，这页用于补齐接口与工厂层理解；从 [安全机制](./security.md) 来，可在这里回看 `security`、`runtime`、`gateway` 所在层次。

## 设计核心

- 所有子系统通过统一接口抽象：`ptr: *anyopaque + vtable`。
- 运行时通过工厂选择实现，替换 provider/channel/tool/memory 不需要改业务层。
- 目标是低开销、可移植、可扩展。

## 子系统与扩展点

| 子系统 | 接口 | 内置实现（节选） | 扩展方式 |
|---|---|---|---|
| AI Models | `Provider` | OpenRouter、Anthropic、OpenAI、Azure OpenAI、Gemini、Vertex AI、Ollama、Groq、Mistral、xAI、DeepSeek、Together、Fireworks、Perplexity、Cohere、Bedrock、Venice、NEAR AI Cloud、Atlas Cloud、Evolink、Eden AI、Cheaper Inference，以及众多 OpenAI-compatible endpoints | 添加 provider 实现并注册 |
| Channels | `Channel` | CLI、Telegram、Signal、Discord、Slack、Matrix、WhatsApp、Nostr、IRC、Lark、Line、DingTalk、Email、OneBot、QQ、MaixCam、Mattermost、iMessage、Web | 添加 channel 实现并注册 |
| Memory | `Memory` | SQLite（hybrid 检索）、Markdown、ClickHouse、PostgreSQL、Redis、LanceDB、Lucid、LRU、API、None | 新增 memory backend |
| Tools | `Tool` | shell、file_read、file_write、file_edit、file_edit_hashed、file_read_hashed、file_append、http_request、web_fetch、web_search、delegate、screenshot、browser_open 等 35+ | 新增 tool 实现 |
| Observability | `Observer` | Noop、Log、File、Multi | 对接监控系统 |
| Runtime | `RuntimeAdapter` | Native、Docker、WASM | 新增 runtime adapter |
| Security | `Sandbox` | Landlock、Firejail、Bubblewrap、Docker(auto) | 新增 sandbox backend |
| Tunnel | `Tunnel` | None、Cloudflare、Tailscale、ngrok、Custom | 新增 tunnel provider |
| Agent Harness | `Harness` | `dsh`（进程内默认）、`native`、`dsh-sidecar`、`freehand` | 新增 harness engine 并注册 |
| Identity | `IdentityConfig` | OpenClaw markdown、AIEOS v1.1 JSON | 新增 identity 格式 |
| Heartbeat | Engine | `HEARTBEAT.md` 周期任务 | - |
| Skills | Loader | `SKILL.md` YAML frontmatter、TOML manifest、JSON manifest | 新增 skill pack 或 manifest 格式 |
| Cron | Scheduler | Cron 表达式 + 一次性定时器，JSON 持久化 | - |
| Peripheral | `Peripheral` | Serial、Arduino、RPi GPIO、STM32/Nucleo | 新增硬件外设驱动 |

## Memory 子系统

| 层 | 实现 |
|---|---|
| Vector 检索 | embedding 以 BLOB 存储在 SQLite，使用 cosine similarity |
| Keyword 检索 | SQLite FTS5 + BM25 |
| Hybrid 合并 | vector + keyword 加权合并 |
| EmbeddingProvider | 通过 vtable 接入 OpenAI/自定义/noop |
| 数据生命周期 | 自动归档 + 清理 |
| 快照迁移 | 全量导出/导入 memory 状态 |
| 引擎 | SQLite（默认）、Markdown、ClickHouse、PostgreSQL、Redis、LanceDB、Lucid、LRU、API、None |

## 架构约束（实战建议）

1. 优先通过新增实现扩展，不直接侵入核心流程。
2. 保持模块职责单一：provider 不跨层依赖 channel 内部。
3. 变更高风险路径（security/runtime/gateway/tools）时，必须补失败路径验证。

## Edge MVP（混合宿主 + WASM 逻辑）

如需边缘部署（Cloudflare Worker）并同时用 Telegram + OpenAI，且把 agent 策略放在 WASM 里，参见：

`examples/edge/cloudflare-worker/`

该模式把网络与 secret 留在边缘宿主，通过替换一个很小的 Zig WASM 模块来更换或更新逻辑。

## 基准快照

以下对比数字来自本机基准（macOS arm64，2026 年 2 月），按 0.8 GHz 边缘硬件归一化。Junclaw 一列使用 v1.1.0 发布：二进制大小来自发布资产，测试与源文件数来自源码树，内存来自 linux/amd64 容器测量（空闲 gateway / dsh 单轮峰值），见[安装指南](./installation.md)。

| | [OpenClaw](https://github.com/openclaw/openclaw) | [NanoBot](https://github.com/HKUDS/nanobot) | [PicoClaw](https://github.com/sipeed/picoclaw) | [ZeroClaw](https://github.com/zeroclaw-labs/zeroclaw) | **[Junclaw](https://github.com/wray-lee/junclaw)** |
|---|---|---|---|---|---|
| **语言** | TypeScript | Python | Go | Rust | **Zig** |
| **内存** | > 1 GB | > 100 MB | < 10 MB | < 5 MB | **空闲 ~2-3 MB / 峰值 ~288 MB** |
| **启动（0.8 GHz）** | > 500 s | > 30 s | < 1 s | < 10 ms | **数毫秒** |
| **二进制大小** | ~28 MB (dist) | N/A（脚本） | ~8 MB | ~8.8 MB | **~6 MB** |
| **测试** | - | - | - | 1,017 | **9,000+** |
| **源文件** | ~400+ | - | - | ~120 | **~370** |
| **成本** | Mac Mini $599 | Linux SBC ~$50 | Linux 板 $10 | 任意 $10 硬件 | **任意 $5 硬件** |

> 用 `/usr/bin/time -l` 对各对比项目的 ReleaseSmall 构建测量。Junclaw 默认构建是零运行时依赖的静态二进制。

本地复现：

```bash
zig build -Doptimize=ReleaseSmall
ls -lh zig-out/bin/junclaw

/usr/bin/time -l zig-out/bin/junclaw --help
/usr/bin/time -l zig-out/bin/junclaw status
```

## 下一步

- 要开始改实现：继续看 [开发指南](./development.md)，再回到本页对照模块边界。
- 要确认 CLI 与用户侧入口：继续看 [命令参考](./commands.md) 与 [配置指南](./configuration.md)。
- 要审视高风险模块：继续看 [安全机制](./security.md) 和 [Gateway API](./gateway-api.md)。

## 相关页面

- [中文文档入口](./README.md)
- [开发指南](./development.md)
- [配置指南](./configuration.md)
- [安全机制](./security.md)
