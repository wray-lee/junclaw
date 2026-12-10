<p align="center"><img src="junclaw.png" alt="Junclaw" width="200" /></p>

<h1 align="center">Junclaw</h1>

<p align="center">Static Zig AI assistant runtime with pluggable agent engines, channels, memory, and browser images.</p>

<p align="center">
  <a href="https://github.com/wray-lee/junclaw/actions/workflows/ci.yml"><img src="https://github.com/wray-lee/junclaw/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/wray-lee/junclaw/releases/latest"><img src="https://img.shields.io/github/v/release/wray-lee/junclaw?label=release" alt="Release" /></a>
  <a href="docs/en/README.md"><img src="https://img.shields.io/badge/docs-junclaw-informational" alt="Documentation" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License: MIT" /></a>
</p>

<p align="center">English | <a href="README.zh-CN.md">简体中文</a></p>

<p align="center">
  <a href="#quick-start">Quick Start</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="#agent-engines">Agent Engines</a> ·
  <a href="#docker-images">Docker Images</a> ·
  <a href="#documentation">Documentation</a> ·
  <a href="#security">Security</a>
</p>

<p align="center">~6 MB static binary (linux-x86_64) · 9,000+ tests · 50+ providers · 20+ channels · Zig 0.16.0</p>

## Why Junclaw

Junclaw ships one static binary with no runtime dependency beyond libc. The v1.1.2 `junclaw-linux-x86_64.bin` release asset is 6.08 MB. Junclaw used about 2-3 MB RSS at idle in container measurements, and a single dsh turn peaked at about 288 MB. Startup takes milliseconds because there is no interpreter or framework layer to initialize.

Every core subsystem sits behind a vtable interface, so we can swap an implementation by changing configuration instead of forking call sites. Junclaw combines several agent engines behind one harness port, ships browser image variants for Firefox WebDriver and Lightpanda, and keeps configuration and environment handling compatible with upstream `nullclaw` deployments.

Full benchmark data lives in [docs/en/architecture.md](docs/en/architecture.md#benchmark-snapshot).

## Features

| Area | What Junclaw ships |
|---|---|
| Binary and footprint | A single static binary of about 6 MB on linux-x86_64, a few MB of RSS at idle, and millisecond startup. |
| Agent engines | Four engines behind one port: `dsh` (default), `native`, `dsh-sidecar`, and opt-in `freehand`, with the `/harness` command for runtime switching. |
| Providers | 50+ providers, including OpenAI-compatible custom endpoints, so any compatible API can be configured as a provider. |
| Channels | 20+ channels, including CLI, Telegram, Discord, Slack, Signal, Matrix, WhatsApp, Web, and webhook transports. |
| Memory | 10 memory engines with SQLite FTS5 keyword search and vector search combined in one hybrid retrieval path. |
| Tools and browser | 35+ tools, MCP support, a Firefox ESR WebDriver `browser` tool, and Lightpanda 1.0.7 over MCP in dedicated images. |
| Security | 6-digit one-time pairing codes, Landlock, Firejail, Bubblewrap, and Docker sandbox backends, ChaCha20-Poly1305 secret encryption, and an SSRF-filtering proxy for browser traffic. |
| Portability | Linux, macOS, Windows, Android, RISC-V, and WASM builds from one codebase. |

## Quick Start

### Release Binary

Download the release binary for your platform from the [latest release](https://github.com/wray-lee/junclaw/releases/latest), install it as `/usr/local/bin/junclaw`, and run `junclaw --version` to verify the install.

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

Windows: download `junclaw-windows-x86_64.zip` from the release page, extract the archive, and run the included `junclaw` executable.

The [installation guide](docs/en/installation.md#option-1-release-binary-junclaw-recommended) lists every platform asset. Homebrew is not a Junclaw channel: the `nullclaw` formula installs upstream nullclaw, not Junclaw.

### Docker

All published images are `linux/amd64` only, published under `ghcr.io/wray-lee/junclaw`. Data persists in the `/nullclaw-data` directory (`/junclaw-data` is an alias), and the image keeps a `/usr/local/bin/nullclaw` symlink for compatibility. If you used the older `nullclaw-data` volume name, see [migrating the volume](docs/en/installation.md#migrating-from-the-nullclaw-data-volume).

```bash
docker pull ghcr.io/wray-lee/junclaw:v1.1.2
docker run --rm -it -v junclaw-data:/nullclaw-data ghcr.io/wray-lee/junclaw:v1.1.2 status
docker run --rm -it -p 127.0.0.1:3000:3000 -v junclaw-data:/nullclaw-data ghcr.io/wray-lee/junclaw:v1.1.2
```

The [installation guide](docs/en/installation.md) covers Docker Compose and the Makefile workflow.

### Build from Source

Building requires **Zig 0.16.0**. Follow the [Zig installation guide](docs/en/zig-installation.md) if `zig version` does not print `0.16.0`.

```bash
git clone https://github.com/wray-lee/junclaw.git
cd junclaw
zig build -Doptimize=ReleaseSmall
zig build -Doptimize=ReleaseSmall -Dharness_dsh=true
zig build test --summary all
```

The default build produces `zig-out/bin/junclaw`. The `-Dharness_dsh=true` build adds the `dsh-sidecar` engine and requires Node at runtime.

### First Run

We create a minimal configuration with the onboarding command, then send a first message:

```bash
junclaw onboard --api-key test-key --provider openrouter
junclaw onboard --interactive
junclaw agent -m "Hello"
junclaw gateway
junclaw status
junclaw doctor
```

The [commands reference](docs/en/commands.md) documents every command, the OpenClaw migration flow, and the upgrade notes for builds at or before 1.1.0.

## Architecture

A message enters through a channel, passes the gateway and the session manager, and reaches the harness port. The selected engine calls providers, memory, and tools; tools run inside the security policy and sandbox. The reply streams back to the channel it came from.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/architecture-en-dark.svg" />
  <img src="assets/architecture-en-light.svg" alt="Junclaw architecture: channels pass through the gateway and sessions to the harness port, which runs one of four engines and calls providers, memory, and sandboxed tools; replies stream back to the channel." width="100%" />
</picture>

Each subsystem is a vtable interface. We implemented channels, providers, tools, memory backends, tunnels, sandboxes, observers, and runtimes against those interfaces, so an operator replaces an implementation through configuration. The [architecture guide](docs/en/architecture.md) lists every subsystem, the memory stack, and the Edge MVP WASM pattern. The [development guide](docs/en/development.md) covers the source layout, project statistics, channel flow coverage, and versioning rules.

## Agent Engines

The `agent.harness` setting selects the engine that runs each turn.

| Value | Engine |
|---|---|
| `dsh` | Default engine. An in-process Zig port of the dsh agent loop aligned to `dsh-v0.2.3-alpha.4`, with JSONL session logs, compaction, approvals, streaming, and reasoning display. `dsh-native` is accepted as an alias. |
| `native` | The upstream agent loop, unchanged. Set `"harness": "native"` to return to it. |
| `dsh-sidecar` | The upstream dsh program running as a Node child process behind the same port. It needs a `-Dharness_dsh=true` build and the `full-dsh` image, and stays pinned to `0.2.1-rc.2`. |
| `freehand` | An engine adapted from Microsoft FreeHand with a minimal prompt and one policy-governed `bash` tool. It is unavailable on Windows. |

At runtime, `/harness [<name>|status]` switches the engine for the current process without a restart and writes the new value to the configuration. Operators upgrading an older fork build must rewrite `"harness": "dsh"` to `"dsh-sidecar"` when the old value meant the sidecar. The [configuration guide](docs/en/configuration.md#agentharness) documents every engine option.

## Docker Images

We publish every variant under `ghcr.io/wray-lee/junclaw` for `linux/amd64`. The workflow files `.github/workflows/image.yml` and `.github/workflows/image-full-dsh.yml`, together with the `Dockerfile`, define the tag sets below.

| Tags | Contents |
|---|---|
| `latest`, `v1.1.2`, `main-<sha>` | Slim Alpine image with the release binary and the in-process `dsh` engine. |
| `main-lightpanda`, `main-lightpanda-<sha>`, `v1.1.2-lightpanda` | Debian image adding Lightpanda 1.0.7 over MCP. |
| `main-browser`, `main-browser-<sha>`, `v1.1.2-browser` | Debian image adding Firefox ESR and geckodriver for the W3C WebDriver `browser` tool. |
| `full-dsh`, `full-dsh-v1.1.2`, `full-dsh-main-<sha>` | Node 26 image adding the `dsh-sidecar` engine. A `full-dsh-v*` tag push or a manual `image-full-dsh` workflow run builds this variant. |
| `full-dsh-browser`, `full-dsh-browser-<sha>`, `v1.1.2-full-dsh-browser` | The `full-dsh` image plus Firefox ESR and geckodriver. |

The [browser guide](docs/en/browser.md) explains the browser backends, and the [installation guide](docs/en/installation.md) covers image selection and local builds.

## Configuration

A minimal working `~/.junclaw/config.json` needs a provider entry, a default model, and an engine selection:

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

Junclaw reads `~/.junclaw` first. When that directory does not exist, Junclaw reads an existing `~/.nullclaw` directory without migrating or deleting it. `JUNCLAW_*` environment variables take precedence over `NULLCLAW_*`, which remain as fallbacks. The configuration format follows the OpenClaw-compatible snake_case layout.

The [configuration guide](docs/en/configuration.md) documents all providers, Vertex AI, the WebChannel Relay, Web Search plus Shell Access, and multi-account routing. The [gateway API guide](docs/en/gateway-api.md) documents the gateway endpoints, A2A v0.3.0, and media transcription.

## Documentation

| Page | English | Chinese |
|---|---|---|
| Overview | [docs/en/README.md](docs/en/README.md) | [docs/zh/README.md](docs/zh/README.md) |
| Beginner guide | [docs/en/beginners-guide.md](docs/en/beginners-guide.md) | [docs/zh/beginners-guide.md](docs/zh/beginners-guide.md) |
| Installation | [docs/en/installation.md](docs/en/installation.md) | [docs/zh/installation.md](docs/zh/installation.md) |
| Zig installation | [docs/en/zig-installation.md](docs/en/zig-installation.md) | [docs/zh/zig-installation.md](docs/zh/zig-installation.md) |
| Configuration | [docs/en/configuration.md](docs/en/configuration.md) | [docs/zh/configuration.md](docs/zh/configuration.md) |
| Commands | [docs/en/commands.md](docs/en/commands.md) | [docs/zh/commands.md](docs/zh/commands.md) |
| Usage and operations | [docs/en/usage.md](docs/en/usage.md) | [docs/zh/usage.md](docs/zh/usage.md) |
| Browser automation | [docs/en/browser.md](docs/en/browser.md) | [docs/zh/browser.md](docs/zh/browser.md) |
| Architecture | [docs/en/architecture.md](docs/en/architecture.md) | [docs/zh/architecture.md](docs/zh/architecture.md) |
| Security | [docs/en/security.md](docs/en/security.md) | [docs/zh/security.md](docs/zh/security.md) |
| Gateway API | [docs/en/gateway-api.md](docs/en/gateway-api.md) | [docs/zh/gateway-api.md](docs/zh/gateway-api.md) |
| MCP | [docs/en/mcp.md](docs/en/mcp.md) | [docs/zh/mcp.md](docs/zh/mcp.md) |
| Subagents | [docs/en/subagents.md](docs/en/subagents.md) | [docs/zh/subagents.md](docs/zh/subagents.md) |
| Voice | [docs/en/voice.md](docs/en/voice.md) | [docs/zh/voice.md](docs/zh/voice.md) |
| Hardware | [docs/en/hardware.md](docs/en/hardware.md) | [docs/zh/hardware.md](docs/zh/hardware.md) |
| Android bridge | [docs/en/android.md](docs/en/android.md) | [docs/zh/android.md](docs/zh/android.md) |
| Termux | [docs/en/termux.md](docs/en/termux.md) | [docs/zh/termux.md](docs/zh/termux.md) |
| External channel plugins | [docs/en/external-channels.md](docs/en/external-channels.md) | [docs/zh/external-channels.md](docs/zh/external-channels.md) |
| Development | [docs/en/development.md](docs/en/development.md) | [docs/zh/development.md](docs/zh/development.md) |

Project documents: [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), [SIGNAL.md](SIGNAL.md).

## Security

Junclaw enforces eight controls by default:

| Control | Behavior |
|---|---|
| Loopback binding | The gateway binds `127.0.0.1` by default and refuses a public bind without a tunnel or an explicit opt-in. |
| Pairing | The gateway issues a 6-digit one-time pairing code that a client exchanges for a bearer token. |
| Workspace scope | `workspace_only` confines file access to the workspace by default. |
| Tunnel requirement | Public binds require an active tunnel (Cloudflare, Tailscale, ngrok, or a custom binary). |
| Sandbox backends | The runtime selects Landlock, Firejail, Bubblewrap, or Docker isolation. |
| Encrypted secrets | Junclaw encrypts stored API keys with ChaCha20-Poly1305 under a local key file. |
| Resource limits | Memory, CPU, disk, and subprocess limits are configurable. |
| Audit logging | Junclaw records a signed audit trail with configurable retention. |

Channel allowlists default to deny: an empty allowlist rejects every inbound message, `"*"` allows every sender as an explicit opt-in, and any other value is an exact-match list. The [security guide](docs/en/security.md) documents the Nostr configuration and the full policy model. [SECURITY.md](SECURITY.md) describes how to report a vulnerability.

## Contributing

We accept implementations against the vtable extension points:

- `Provider` implementations live in `src/providers/`.
- `Channel` implementations live in `src/channels/`.
- `Tool` implementations live in `src/tools/`.
- `Memory` backends live in `src/memory/`.
- `Tunnel` implementations live in `src/tunnel.zig`.
- `Sandbox` backends live in `src/security/`.
- `Peripheral` implementations live in `src/peripherals.zig`.
- `Skill` packs live in `~/.junclaw/workspace/skills/`.

Send Junclaw changes as pull requests to [wray-lee/junclaw](https://github.com/wray-lee/junclaw). We track upstream pull requests in [nullclaw/nullclaw#1066](https://github.com/nullclaw/nullclaw/issues/1066). [CONTRIBUTING.md](CONTRIBUTING.md) lists the validation commands, and the [development guide](docs/en/development.md) documents the source layout and versioning rules.

## Fork Notice

`junclaw` is a personal hard fork of [nullclaw/nullclaw](https://github.com/nullclaw/nullclaw), maintained by [wray-lee](https://github.com/wray-lee). We sync upstream by merge, never by rebase.

The binary is now named `junclaw`, the configuration directory is `~/.junclaw`, and the environment prefix is `JUNCLAW_*`. Junclaw keeps backward compatibility deliberately: Docker images keep the `/usr/local/bin/nullclaw` symlink and the `/nullclaw-data` path with `/junclaw-data` as an alias, an existing `~/.nullclaw` directory and `NULLCLAW_*` variables still work as fallbacks, and an installed `nullclaw` service unit is still recognized and can be uninstalled. Upstream projects remain separate: [nullhub](https://github.com/nullclaw/nullhub) installs upstream nullclaw, and the Homebrew `nullclaw` formula installs upstream nullclaw as well.

Junclaw is pure open source software with no token, no cryptocurrency, and no financial instrument of any kind.

## License

The code is MIT licensed. See [LICENSE](LICENSE); the upstream copyright notice is retained.

`junclaw.png` is an AI-generated fan work depicting Junko, a character from the Touhou Project. Touhou Project copyright belongs to Team Shanghai Alice. The icon is for non-commercial use only, and commercial use is not authorized.
