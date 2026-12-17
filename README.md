# ccbox / ocbox / qcbox / cxbox / ompbox

Opinionated, containerized AI coding harness environments for Fedora.

[![Build and Push Container Image](https://github.com/guimou/ccbox/actions/workflows/build-and-push.yml/badge.svg)](https://github.com/guimou/ccbox/actions/workflows/build-and-push.yml)

## What is this?

This project is my personal take on running AI coding harnesses inside a container. One repo produces five images and five launchers, sharing the same base environment:

| Launcher | Harness | Image |
|----------|---------|-------|
| `ccbox` | [Claude Code](https://claude.com/product/claude-code) | `quay.io/guimou/ccbox` |
| `ocbox` | [OpenCode](https://opencode.ai) | `quay.io/guimou/ocbox` |
| `qcbox` | [Qwen Code](https://github.com/QwenLM/qwen-code) | `quay.io/guimou/qcbox` |
| `cxbox` | [Codex CLI](https://github.com/openai/codex) | `quay.io/guimou/cxbox` |
| `ompbox` | [Oh My Pi](https://github.com/can1357/oh-my-pi) | `quay.io/guimou/ompbox` |

All five provide:

- **Isolation** - Only the current project directory is mounted; each project gets its own history and session data
- **Multi-session** - Run multiple sessions simultaneously in the same project
- **Consistency** - Same Fedora-based environment everywhere, with common dev tools pre-installed
- **Multi-platform** - Supports both x86_64/amd64 and ARM64 (Apple Silicon)
- **Rootless Podman** - Runs without root privileges using user namespaces
- **SELinux support** - Works out of the box on Fedora with proper volume labeling
- **Optional firewall** - Restrict outbound network to an allowlist (Linux only)

## Installation

### Prerequisites

- [Podman](https://podman.io/docs/installation) installed and configured for rootless operation, with `catatonit` available (the container init behind `podman run --init`; on Fedora, `sudo dnf install catatonit` if it is missing)
- Fedora Linux (or compatible distribution) or macOS with [Podman Desktop](https://podman-desktop.io/downloads)

### Option 1: Download the scripts (simplest)

Download the shared engine (`box-common.sh`) plus the launcher(s) you want into the same folder:

```bash
mkdir -p ~/.local/bin
curl -fsSL https://raw.githubusercontent.com/guimou/ccbox/main/lib/box-common.sh -o ~/.local/bin/box-common.sh
curl -fsSL https://raw.githubusercontent.com/guimou/ccbox/main/ccbox -o ~/.local/bin/ccbox
chmod +x ~/.local/bin/ccbox
# Repeat the last two lines for ocbox / qcbox / cxbox if desired
curl -fsSL https://raw.githubusercontent.com/guimou/ccbox/main/ocbox -o ~/.local/bin/ocbox
chmod +x ~/.local/bin/ocbox
# and
curl -fsSL https://raw.githubusercontent.com/guimou/ccbox/main/qcbox -o ~/.local/bin/qcbox
chmod +x ~/.local/bin/qcbox
# and
curl -fsSL https://raw.githubusercontent.com/guimou/ccbox/main/cxbox -o ~/.local/bin/cxbox
chmod +x ~/.local/bin/cxbox
# and
curl -fsSL https://raw.githubusercontent.com/guimou/ccbox/main/ompbox -o ~/.local/bin/ompbox
chmod +x ~/.local/bin/ompbox
```

With this install the image tag defaults to `latest`; use `--claude-version` (or `--opencode-version` / `--qwen-version` / `--codex-version` / `--omp-version`) to pin one.

### Option 2: Clone the repository

Cloning gives you the version pin files and lets you build images locally (`--build`). Symlink the launchers you use (symlinks are resolved back to the repo):

```bash
git clone https://github.com/guimou/ccbox.git
ln -sf "$(pwd)/ccbox/ccbox" ~/.local/bin/ccbox
ln -sf "$(pwd)/ccbox/ocbox" ~/.local/bin/ocbox
ln -sf "$(pwd)/ccbox/qcbox" ~/.local/bin/qcbox
ln -sf "$(pwd)/ccbox/cxbox" ~/.local/bin/cxbox
ln -sf "$(pwd)/ccbox/ompbox" ~/.local/bin/ompbox
```

Either way, make sure `~/.local/bin` is in your PATH. Run `ccbox --install` for OS and shell-specific instructions.

## Quick Start

```bash
cd your-project

ccbox            # Run Claude Code in the current directory
ocbox            # Run OpenCode
qcbox            # Run Qwen Code
cxbox            # Run Codex CLI
ompbox           # Run Oh My Pi
```

The container image is pulled automatically on first run. A few common flags:

```bash
ccbox --with-firewall     # Restrict outbound network (Linux only)
ccbox --build             # Build the image locally (development, Apple Silicon)
ccbox --build-base        # Also rebuild the shared base image locally
ccbox --local             # Use the locally-built image
ccbox -- --version        # Pass arguments to the harness CLI
ccbox --settings redhat   # Use ~/.claude/settings-redhat.json as settings.json
ompbox --profile red      # Launch with a host-side account profile (~/.omp/profiles/red)
ccbox --help              # All options
```

All agent sessions share one memory budget (80% of RAM by default; set `CODEBOX_MEMORY_MAX=24G` per machine), so a runaway agent gets OOM-killed instead of freezing your desktop. See [Memory Budget](docs/usage.md#memory-budget).

API keys and provider settings are forwarded from host environment variables (e.g. `ANTHROPIC_API_KEY`, Vertex AI, Bedrock) — see the [usage guide](docs/usage.md#api-provider-configuration) for exactly what is passed per launcher.

> **Breaking change:** host credential *store* files and your GitHub token are no longer passed by default. Pass:

- `--with-gcloud` to mount `~/.config/gcloud` (e.g. for Vertex AI), 
- `--with-gitconfig` to mount `~/.gitconfig`,
- `--with-github-app` to give the agent its own GitHub identity, limited to the current repository (see [the guide](docs/github-app.md)),
- `--with-project-pat` to pass a GitHub PAT saved in the project (`.codebox/github-token`), or `--with-personal-token` to pass your own `gh` token (see [GitHub Authentication](docs/usage.md#github-authentication)),
- `--with-credentials` to mount the harness credential store file — `~/.claude/.credentials.json` (ccbox), `~/.local/share/opencode/auth.json` (ocbox), `~/.qwen/oauth_creds.json` (qcbox), `~/.codex/auth.json` (cxbox), `~/.omp/.env` and `~/.omp/agent/.env` (ompbox, read-only dotenv API keys).

Note this does **not** cover the always-mounted main config (`~/.claude/settings.json`, `~/.config/opencode/opencode.json`, `~/.qwen/settings.json`, `~/.codex/config.toml`, `~/.omp/agent/config.yml`): any key stored in those is passed regardless of `--with-credentials`. OAuth logins done with `/login` inside an ompbox container stay per project (see [docs/usage.md](docs/usage.md#credentials)).

## Kubernetes / OpenShift

The same launchers run inside a long-lived pod, with the pod playing the role of your workstation: rsh in, `cd ~/repos/<repo>`, run `ccbox`. The harness starts through Apptainer from a SIF converted from the same image, with the same per-project isolation. See [docs/kubernetes.md](docs/kubernetes.md).

## Documentation

| Document | Contents |
|----------|----------|
| [docs/usage.md](docs/usage.md) | All flags, provider configuration, GitHub auth, version pinning, firewall, clipboard, agent teams, platform notes, included tools |
| [docs/github-app.md](docs/github-app.md) | Giving agents their own GitHub identity: creating the Apps, limitations, troubleshooting |
| [docs/architecture.md](docs/architecture.md) | How images, launchers, mounts, and per-project isolation work; what data lives where for each harness |
| [docs/development.md](docs/development.md) | Building locally, adding packages/domains, CI/CD and release process |
| [docs/kubernetes.md](docs/kubernetes.md) | Running the launchers in a long-lived pod on Kubernetes/OpenShift (Apptainer runtime, RWX volume, SCC, egress policy) |

See [CONTRIBUTING.md](CONTRIBUTING.md) for contribution guidelines.

## License

[Apache License 2.0](LICENSE.md)
