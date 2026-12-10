# Development

This page is for contributors. The goal is to help you set up the repo, make a focused change, validate it, and open a PR without guesswork.

## Page Guide

**Who this page is for**

- Contributors preparing a local dev environment
- Maintainers validating changes before opening or reviewing a PR
- Doc or code authors checking the repo workflow and validation baseline

**Read this next**

- Open [Architecture](./architecture.md) before touching unfamiliar subsystems
- Open [Commands](./commands.md) if your change affects CLI behavior or docs
- Open [README](./README.md) if you need the broader English docs map

**If you came from ...**

- [README](./README.md): this page narrows the path to contributor-specific setup and validation
- [Commands](./commands.md): come here when a CLI change also needs workflow, testing, or PR guidance
- `AGENTS.md`: use this page for the practical day-to-day contributor checklist

## Before You Edit

- Development and testing are pinned to **Zig 0.16.0**. If you need Zig on Debian, use [Zig Installation](./zig-installation.md).
- Read `AGENTS.md` before code changes.
- Read `CLAUDE.md` if you need more project context, validation rules, or subsystem guidance.
- If you use the repository flake, both `nix build` and `nix develop` are pinned to **Zig 0.16.0**.

Check your Zig version first:

```bash
zig version
```

## Local Build and Test

```bash
zig build
zig build -Doptimize=ReleaseSmall
zig build test --summary all
```

At minimum, run this before opening a PR for code changes:

```bash
zig build test --summary all
```

## Common Build Flags

```bash
zig build -Dchannels=telegram,cli
zig build -Dengines=base,sqlite
zig build -Dtarget=x86_64-linux-musl
zig build -Dversion=2026.3.1
```

Notes:

- `channels`: limit which channel implementations are compiled in
- `engines`: limit memory engines in the build
- `target`: cross-compile target triple
- `version`: override the embedded version string (`dev` by default; release workflow injects the git tag)

## Recommended Workflow

1. Read the target module and nearby tests first.
2. Keep each PR focused on one concern.
3. Update docs and tests as part of the same change.
4. Validate before you open the PR.

## Documentation Sync

If your change affects users, operators, or contributors, update the related docs in the same PR:

- Landing page: `README.md`
- English docs: `docs/en/`
- Chinese docs: `docs/zh/`
- Security policy: `SECURITY.md`
- Specialized deployment guide: `SIGNAL.md`
- Contribution guide: `CONTRIBUTING.md`

Documentation should stay:

- task-oriented
- copy-paste friendly
- consistent with `src/main.zig` and the current config schema
- synchronized across English and Chinese when both audiences are affected

## Git Hooks

Enable the repository hooks once per clone:

```bash
git config core.hooksPath .githooks
```

Hooks included:

- `pre-commit` runs `zig fmt --check src/`
- `pre-push` runs `zig build test --summary all`

## Validation Before PR

### Docs-only changes

Recommended:

```bash
git diff --check
```

Also verify links, paths, and command examples manually.

### Code changes

Required:

```bash
zig build test --summary all
```

### Release-sensitive changes

Also run:

```bash
zig build -Doptimize=ReleaseSmall
```

## PR Guidance

Your PR description should explain:

1. what changed
2. why it changed
3. what validation you ran
4. any risks or follow-up work

Suggested template:

```text
## Summary
- ...

## Validation
- zig build test --summary all

## Notes
- ...
```

## High-Frequency Paths

| Path | Purpose |
|---|---|
| `src/main.zig` | CLI command routing |
| `src/config.zig` | Config loading and environment overrides |
| `src/gateway.zig` | Gateway and webhooks |
| `src/security/` | Security and sandboxing |
| `src/providers/` | Model providers |
| `src/channels/` | Messaging channels |
| `src/tools/` | Tool implementations |
| `src/memory/` | Memory backends and retrieval |

## More Reading

- Architecture: `docs/en/architecture.md`
- Commands: `docs/en/commands.md`
- Contribution guide: `CONTRIBUTING.md`
- Engineering protocol: `AGENTS.md`

## Source Layout

```
src/
  main.zig              CLI entry point + argument parsing
  root.zig              Module hierarchy (public API)
  config.zig            JSON config loader + 30 sub-config structs
  agent.zig             Native agent loop, auto-compaction, tool dispatch
  harness/              Agent-engine port: dsh (default), native, dsh-sidecar, freehand
  daemon.zig            Daemon supervisor with exponential backoff
  gateway.zig           HTTP gateway (rate limiting, idempotency, pairing)
  channels/             20+ channel implementations (telegram, signal, discord, slack, nostr, matrix, whatsapp, line, lark, onebot, mattermost, qq, ...)
  providers/            50+ AI provider integrations
  memory/               SQLite backend, embeddings, vector search, hygiene, snapshots
  tools/                35+ tool implementations
  security/             Secrets (ChaCha20), sandbox backends (landlock, firejail, ...)
  cron.zig              Cron scheduler with JSON persistence
  health.zig            Component health registry
  tunnel.zig            Tunnel vtable (cloudflare, ngrok, tailscale, custom)
  peripherals.zig       Hardware peripheral vtable (serial, Arduino, RPi, Nucleo)
  runtime.zig           Runtime vtable (native, docker, WASM)
  skillforge.zig        Skill discovery (GitHub), evaluation, integration
  ...
```

`harness/` is the agent-engine port layer and contains four engines: `dsh` (in-process default), `native`, `dsh-sidecar`, and `freehand`.

## Channel Flow Coverage

Channel CJM coverage (ingress parsing/filtering, session key routing, account propagation, bus handoff) is validated by tests in:

- `src/channel_manager.zig` (runtime channel registration/start semantics + listener mode wiring)
- `src/config.zig` (OpenClaw-compatible `channels.*.accounts` parsing, multi-account selection/ordering, aliases)
- `src/gateway.zig` (Telegram/WhatsApp/LINE/Lark routed session keys from webhook payloads)
- `src/daemon.zig` (gateway-loop inbound route resolution for Discord/QQ/OneBot/Mattermost/MaixCam)
- `src/channels/discord.zig`, `src/channels/mattermost.zig`, `src/channels/qq.zig`, `src/channels/onebot.zig`, `src/channels/signal.zig`, `src/channels/line.zig`, `src/channels/whatsapp.zig` (per-channel inbound/outbound contracts)

## Project Stats

```
Language:     Zig 0.16.0
Source files: ~370
Tests:        9,000+
Binary:       ~6 MB (ReleaseSmall, including the dsh engine)
RSS:          ~2-3 MB idle; ~288 MB peak during a dsh turn
```

## Versioning

junclaw releases use **semver** (`vMAJOR.MINOR.PATCH`) - latest `v1.1.2` (2026-10-28, see [Releases](https://github.com/wray-lee/junclaw/releases)). The version is recorded in `build.zig.zon`.

- **Tag format:** `vX.Y.Z` (e.g. `v1.1.2`)
- **Release binaries derive their embedded version from the git tag** (`v...` -> `junclaw --version`)
- **Non-release builds default to `dev`** unless you override with `zig build -Dversion=...`
- **1.x:** config and CLI may still change between minor releases; fork-only features are documented in [CHANGELOG.md](../../CHANGELOG.md)
- **`junclaw --version`** prints the current version

Upstream nullclaw uses CalVer (`YYYY.M.D`, e.g. `v2026.2.20`); its tags are not junclaw releases.

## Next Steps

- Read [Architecture](./architecture.md) before editing deeper runtime, security, or provider code
- Use [Commands](./commands.md) when your change touches the CLI surface or examples
- Open [CONTRIBUTING.md](../../CONTRIBUTING.md) before preparing the final PR description and review flow

## Related Pages

- [README](./README.md)
- [Installation](./installation.md)
- [Configuration](./configuration.md)
- [Commands](./commands.md)
