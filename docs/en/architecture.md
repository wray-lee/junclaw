# Architecture

Junclaw uses a vtable-driven pluggable architecture. Most capabilities are extended by implementing interfaces and registering factories.

## Page Guide

**Who this page is for**

- Contributors learning the main subsystem boundaries before editing code
- Reviewers checking whether a change follows the vtable and factory extension model
- Integrators deciding where a new provider, channel, tool, memory backend, or runtime fits

**Read this next**

- Open [Development](./development.md) before making repo changes or running contributor validation flows
- Open [Security](./security.md) if your design touches gateway, sandbox, tools, or exposure boundaries
- Open [README](./README.md) if you need the broader English docs map around this contributor-focused view

**If you came from ...**

- [Development](./development.md): this page gives the subsystem map behind the contributor workflow
- [README](./README.md): this is the deeper design path once you know you need implementation-level context
- `AGENTS.md`: use this page to connect repo guardrails with the concrete module layout and extension seams

## Core Design

- Subsystems are abstracted via interfaces using `ptr: *anyopaque + vtable`.
- Runtime implementation is selected through factories.
- Provider/channel/tool/memory swaps should not require core orchestration rewrites.

## Subsystems and Extension Points

| Subsystem | Interface | Built-in implementations (partial) | Extension approach |
|---|---|---|---|
| AI Models | `Provider` | OpenRouter, Anthropic, OpenAI, Azure OpenAI, Gemini, Vertex AI, Ollama, Groq, Mistral, xAI, DeepSeek, Together, Fireworks, Perplexity, Cohere, Bedrock, Venice, NEAR AI Cloud, Atlas Cloud, Evolink, Eden AI, Cheaper Inference, and many OpenAI-compatible endpoints | Add provider implementation + register |
| Channels | `Channel` | CLI, Telegram, Signal, Discord, Slack, Matrix, WhatsApp, Nostr, IRC, Lark, Line, DingTalk, Email, OneBot, QQ, MaixCam, Mattermost, iMessage, Web, Teams, Max | Add channel implementation + register |
| Memory | `Memory` | SQLite (hybrid retrieval), Markdown, ClickHouse, PostgreSQL, Redis, LanceDB, Lucid, LRU, API, None | Add memory backend |
| Tools | `Tool` | shell, file_read, file_write, file_edit, file_edit_hashed, file_read_hashed, file_append, http_request, web_fetch, web_search, delegate, screenshot, browser_open, and 20+ more | Add tool implementation |
| Observability | `Observer` | Noop, Log, File, Multi | Add observer backend |
| Runtime | `RuntimeAdapter` | Native, Docker, WASM | Add runtime adapter |
| Security | `Sandbox` | Landlock, Firejail, Bubblewrap, Docker(auto) | Add sandbox backend |
| Tunnel | `Tunnel` | None, Cloudflare, Tailscale, ngrok, Custom | Add tunnel provider |
| Agent Harness | `Harness` | `dsh` (in-process default), `native`, `dsh-sidecar`, `freehand` | Add a harness engine and register it |
| Identity | `IdentityConfig` | OpenClaw markdown, AIEOS v1.1 JSON | Add an identity format |
| Heartbeat | Engine | `HEARTBEAT.md` periodic tasks | - |
| Skills | Loader | `SKILL.md` YAML frontmatter, TOML manifest, JSON manifest | Add a skill pack or manifest format |
| Cron | Scheduler | Cron expressions + one-shot timers, JSON persistence | - |
| Peripheral | `Peripheral` | Serial, Arduino, RPi GPIO, STM32/Nucleo | Add hardware driver |

## Memory Stack

| Layer | Implementation |
|---|---|
| Vector retrieval | Embeddings as BLOB in SQLite, cosine similarity search |
| Keyword retrieval | SQLite FTS5 with BM25 |
| Hybrid merge | Weighted vector + keyword merge |
| Embeddings | `EmbeddingProvider` vtable (OpenAI/custom/noop) |
| Data hygiene | Automatic archive and purge |
| Snapshots | Full export/import migration path |
| Engines | SQLite (default), Markdown, ClickHouse, PostgreSQL, Redis, LanceDB, Lucid, LRU, API, None |

## Practical Constraints

1. Prefer extension through implementations, not invasive core rewrites.
2. Keep subsystem boundaries strict (avoid cross-subsystem internals coupling).
3. For high-risk paths (`security/runtime/gateway/tools`), include boundary/failure-path validation.

## Edge MVP (Hybrid Host + WASM Logic)

If you want edge deployment (Cloudflare Worker) with Telegram + OpenAI while keeping agent policy in WASM, see:

`examples/edge/cloudflare-worker/`

This pattern keeps networking/secrets in the edge host and lets you swap/update logic by replacing a tiny Zig WASM module.

## Benchmark Snapshot

Comparison figures from a local machine benchmark (macOS arm64, Feb 2026), normalized for 0.8 GHz edge hardware. The Junclaw column uses the v1.1.0 release: binary size from the release asset, tests and source files from the tree, memory from the linux/amd64 container measurements (idle gateway / peak during a dsh turn) in [Installation](./installation.md).

| | [OpenClaw](https://github.com/openclaw/openclaw) | [NanoBot](https://github.com/HKUDS/nanobot) | [PicoClaw](https://github.com/sipeed/picoclaw) | [ZeroClaw](https://github.com/zeroclaw-labs/zeroclaw) | **[Junclaw](https://github.com/wray-lee/junclaw)** |
|---|---|---|---|---|---|
| **Language** | TypeScript | Python | Go | Rust | **Zig** |
| **RAM** | > 1 GB | > 100 MB | < 10 MB | < 5 MB | **~2-3 MB idle / ~288 MB peak** |
| **Startup (0.8 GHz)** | > 500 s | > 30 s | < 1 s | < 10 ms | **few ms** |
| **Binary Size** | ~28 MB (dist) | N/A (scripts) | ~8 MB | ~8.8 MB | **~6 MB** |
| **Tests** | - | - | - | 1,017 | **9,000+** |
| **Source Files** | ~400+ | - | - | ~120 | **~370** |
| **Cost** | Mac Mini $599 | Linux SBC ~$50 | Linux Board $10 | Any $10 hardware | **Any $5 hardware** |

> Measured with `/usr/bin/time -l` on ReleaseSmall builds for the compared projects. The default Junclaw build is a static binary with zero runtime dependencies.

Reproduce locally:

```bash
zig build -Doptimize=ReleaseSmall
ls -lh zig-out/bin/junclaw

/usr/bin/time -l zig-out/bin/junclaw --help
/usr/bin/time -l zig-out/bin/junclaw status
```

## Next Steps

- Read [Development](./development.md) for contributor workflow, validation expectations, and PR prep
- Review [Security](./security.md) before changing any high-risk subsystem named on this page
- Return to [README](./README.md) if you want the broader docs map after this design overview

## Related Pages

- [README](./README.md)
- [Development](./development.md)
- [Security](./security.md)
- [Commands](./commands.md)
