# AGENTS.md

This file provides guidance to AI coding agents (Claude Code, OpenCode, Qwen Code, Codex CLI, Oh My Pi) when working with code in this repository.

## Project Overview

Containerized AI coding harness development environments for Fedora. Runs in Podman rootless mode with SELinux support and optional network firewall restrictions.

One repo produces five images/launchers from a shared base image, a harness Dockerfile and a launcher engine:

| Launcher | Harness | Image | Version pin file | Firewall overlay |
|----------|---------|-------|------------------|------------------|
| `ccbox` | Claude Code | `quay.io/guimou/ccbox` | `CLAUDE_VERSION` | `firewall-domains-claude.txt` |
| `ocbox` | OpenCode | `quay.io/guimou/ocbox` | `OPENCODE_VERSION` | `firewall-domains-opencode.txt` |
| `qcbox` | Qwen Code | `quay.io/guimou/qcbox` | `QWENCODE_VERSION` | `firewall-domains-qwencode.txt` |
| `cxbox` | Codex CLI | `quay.io/guimou/cxbox` | `CODEX_VERSION` | `firewall-domains-codex.txt` |
| `ompbox` | Oh My Pi | `quay.io/guimou/ompbox` | `OMP_VERSION` | `firewall-domains-omp.txt` |

The image is built in two stages. `Dockerfile.base` holds everything harness-independent (Fedora, OS packages, runtimes, tools) and is published once as `quay.io/guimou/codebox-base`, tagged by the content of its inputs (`Dockerfile.base`, `os-packages.txt`, `init-firewall.sh`). `Dockerfile` starts `FROM ${BASE_IMAGE}` and only adds the harness, selected via the `HARNESS` build arg (`claude` / `opencode` / `qwencode` / `codex` / `omp`) and its version via `HARNESS_VERSION`. Each harness build is therefore small and independent of the others.

## Run

By default, the container image is pulled from `quay.io/guimou/ccbox` (or `ocbox`/`qcbox`/`cxbox`/`ompbox`).

```bash
# Launch with latest image from registry
./ccbox

# Launch with specific version from registry
./ccbox --claude-version <version>

# Launch with locally-built image
./ccbox --local

# Launch with network firewall
./ccbox --with-firewall

# Start with all customizations disabled (troubleshooting)
./ccbox --safe-mode

# Disable clipboard access (for extra security)
./ccbox --no-clipboard

# Use ~/.claude/settings-redhat.json as the container's settings.json (or CCBOX_SETTINGS=redhat)
./ccbox --settings redhat

# Mount ~/.claude/.credentials.json (API key or OAuth, shared across projects)
./ccbox --with-credentials

# Mount ~/.local/share/opencode/auth.json (provider credentials, shared across projects)
./ocbox --with-credentials

# Mount ~/.qwen/oauth_creds.json (Qwen OAuth, shared across projects)
./qcbox --with-credentials

# Mount ~/.codex/auth.json (API key or ChatGPT OAuth, shared across projects)
./cxbox --with-credentials

# Mount ~/.omp/.env and ~/.omp/agent/.env (dotenv API keys, shared across projects)
./ompbox --with-credentials

# Enable agent teams (experimental)
./ccbox --with-teams

# Agent teams with split-pane mode (tmux)
./ccbox --with-teams --with-tmux

# Pass arguments directly to claude
./ccbox -- --version

# List active sessions for current project
./ccbox --list-sessions

# Shared memory budget for all agent sessions (default 80% of RAM; set per machine)
CODEBOX_MEMORY_MAX=24G ./ccbox
# Limit for one session inside that budget (default half of it)
CODEBOX_MEMORY_SESSION_MAX=8G ./ccbox
./ccbox --no-memory-limit

# Open a bash shell in the container instead of the harness (same mounts, for troubleshooting)
./ccbox --shell

# OpenCode, Qwen Code, Codex and Oh My Pi work the same way (same common flags)
./ocbox
./ocbox --opencode-version <version>
./qcbox
./qcbox --qwen-version <version>
./cxbox
./cxbox --codex-version <version>
./ompbox
./ompbox --omp-version <version>
```

`--with-teams`, `--with-tmux`, `--safe-mode`, and `--settings` are Claude Code specific (ccbox only).

Multiple sessions can run simultaneously in the same project. Each session gets a unique container name with a session ID suffix, while sharing project data (history, todos, plans, tasks).

## Build (Development)

For local development, you can build the image locally:

```bash
# Build locally (for development)
./ccbox --build

# Build specific version locally
./ccbox --build --claude-version <version>

# Also rebuild the base image locally (after editing Dockerfile.base / os-packages.txt, or on Apple Silicon)
./ccbox --build-base
```

`--build` builds only the harness layer on top of the base image: a locally built `codebox-base:latest` if one exists, otherwise the published `quay.io/guimou/codebox-base:latest` (on arm64 hosts the base is built natively since the published one is x86_64 only).

## File Structure

- `Dockerfile.base` - Harness-independent base image (Fedora 44, OS packages, runtimes, tools), published as `quay.io/guimou/codebox-base`
- `Dockerfile` - Harness image built `FROM ${BASE_IMAGE}`, parameterized by `HARNESS`/`HARNESS_VERSION` build args
- `os-packages.txt` - DNF packages to install (one per line)
- `firewall-domains.txt` - Allowed network domains common to all harnesses (one per line)
- `firewall-domains-{claude,opencode,qwencode,codex,omp}.txt` - Harness-specific allowed domains, concatenated with the common file at build time into `/etc/codebox/firewall-domains.txt`
- `init-firewall.sh` - Firewall initialization script (iptables/ipset)
- `lib/box-common.sh` - Shared launcher engine (sourced by all five launchers): runtime-neutral session spec (`add_mount` / `add_env`) plus two runtime backends that render it, Podman (`podman run`, workstation) and Apptainer (`apptainer exec` on a SIF, long-lived pod; selected with `--runtime` / `CODEBOX_RUNTIME`)
- `tests/render-test.sh` + `tests/golden/` - Golden test of the rendered command line for every launcher (stub runtime; run it, and re-record when a change to mounts/env is intended)
- `tests/github-app-test.sh` - Functional test of `--with-github-app` (host helper against a stub `curl`, plus the credential helper, `gh` wrapper and commit hook; needs `openssl` on the host)
- `tests/clipboard-bridge-test.sh` - Functional test of the clipboard image bridge (host helper + container shim against a stub `wl-paste`, including the SSH-forwarded source)
- `ccbox` / `ocbox` / `qcbox` / `cxbox` / `ompbox` - Host launch scripts (thin wrappers defining harness identity, mounts, and env passthrough)
- `CLAUDE_VERSION` / `OPENCODE_VERSION` / `QWENCODE_VERSION` / `CODEX_VERSION` / `OMP_VERSION` - Version pin files (overridden by `--claude-version` / `--opencode-version` / `--qwen-version` / `--codex-version` / `--omp-version`)
- `k8s/` - Running in a long-lived pod on Kubernetes/OpenShift: `Containerfile` + `entrypoint.sh` (CentOS Stream 9 pod image `quay.io/guimou/codebox-pod`: Apptainer, tmux, the launchers; no dev tooling, that is in the SIF), `cluster/` (SCC + ClusterRole, cluster-admin, once), `base/` + `overlays/example/` (kustomize: service account, PVC, Deployment; the overlay sets namespace, RWX storage class, optional env Secret), `gen-egress-firewall.sh` (OVN EgressFirewall from the firewall domain lists, the pod-level replacement for `--with-firewall`)
- `integrations/herdr-app-agent-memory/` - Herdr app mod (gpui-kit JavaScript panel, installed as `~/.config/herdr-app/mods/agent-memory`): maps each agent to its codebox container via the terminal's foreground `podman run --name`, shows per-agent working set (cgroup `memory.current` minus `inactive_file`) and the `codebox.slice` budget, toasts near `memory.high`; `agent_mem.py` (stdlib Python) reads the cgroups/`/proc` for it, `logic.js` holds the pure helpers
- `integrations/clipboard-ssh/` - Clipboard image server for the machine the user types on (`codebox-clipboard-serve` + systemd user socket/service units), reached by a remote launcher's clipboard bridge through an SSH-forwarded unix socket
- `docs/` - User-facing documentation: `usage.md`, `architecture.md`, `development.md`, `kubernetes.md`, `github-app.md` (README holds only the minimum and links here — keep them in sync when changing behavior)

## What's Included

The container comes pre-installed with tools commonly used by Claude Code plugins and skills.

### Editors & Terminal
- **vim**, **nano** - Text editors
- **tmux** - Terminal multiplexer (for agent teams split-pane mode)

### Search & Navigation
- **ripgrep** (`rg`) - Fast recursive grep
- **fd** (`fd-find`) - User-friendly find alternative
- **tree** - Directory structure visualization

### Languages & Runtimes
- **Node.js** with npm, pnpm, and yarn
- **Python 3** with pip and virtualenv
- **uv** (`uv`, `uvx`) - Fast Python package/project manager

### LSP Servers (for Claude Code LSP plugins)
- **typescript-language-server** + **typescript** - TypeScript/JavaScript/React code intelligence
- **pyright** - Python code intelligence and type checking

### TypeScript/JavaScript Tools
- **prettier** - Code formatter
- **tsx** - Run TypeScript files directly

### Python Tools
- **pytest** with pytest-asyncio and pytest-cov - Test runner, async support, and coverage
- **mypy** - Static type checker
- **httpx** - Modern HTTP client
- **ruff** - Fast Python linter (also available as `python3 -m ruff`)

### Build Tools
- **make**, **cmake** - Build systems
- **gcc**, **g++** - C/C++ compilers
- **pkg-config** - Library configuration

### Version Control
- **git**, **gh** (GitHub CLI)

### Diagram Generation
- **graphviz** (`dot`) - Diagram generation

### Database Clients
- **sqlite**, **psql** (PostgreSQL), **mysql**, **redis-cli**

### Browser (Headless)
- **chromium** - System Chromium for Playwright MCP and browser automation (auto-configured via environment variables and config file)

### DevOps
- **helm** - Kubernetes package manager (Helm 4; install `helm3` if you need Helm 3 compatibility)
- **kubectl** - Kubernetes CLI
- **ansible** - Configuration management

### Code Quality
- **ruff** - Fast Python linter
- **ShellCheck** - Shell script analyzer
- **prettier** - TypeScript/JavaScript formatter

### Process & Data Tools
- **lsof** - Process/port inspection
- **jq** - JSON processing
- **yq** - YAML processing

### Networking
- **curl** - HTTP client
- **openssh-clients** - SSH/SCP
- **bind-utils** - DNS tools (dig, nslookup)

## Configuration

### Adding OS Packages
Edit `os-packages.txt` and rebuild:
```bash
echo "package-name" >> os-packages.txt
./ccbox --build
```

### Adding Allowed Domains
Edit `firewall-domains.txt` (all harnesses) or the harness-specific overlay (e.g. `firewall-domains-opencode.txt`) and rebuild:
```bash
echo "example.com" >> firewall-domains.txt
./ccbox --build
```

### Pinning Claude Code Version
Create a `CLAUDE_VERSION` file to pin the version (useful for teams):
```bash
echo "<version>" > CLAUDE_VERSION
./ccbox  # Will use the specified version
```
The `--claude-version` CLI flag takes precedence over the file.

### Playwright MCP Plugin
The container is pre-configured for the official [Playwright MCP plugin](https://github.com/anthropics/claude-plugins-official/tree/main/external_plugins/playwright). System Chromium is used instead of Playwright's bundled browser download.

When enabling the plugin through Claude Code, it works out of the box via environment variables (`PLAYWRIGHT_MCP_EXECUTABLE_PATH`, `PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH`).

If you encounter issues with browser detection, pass the config file explicitly in your project's MCP config:
```json
{
  "playwright": {
    "command": "npx",
    "args": [
      "@playwright/mcp@latest",
      "--config", "/home/coder/.playwright-mcp-config.json"
    ]
  }
}
```

### Vertex AI Support
Set environment variables before launching to use Vertex AI:
```bash
export CLAUDE_CODE_USE_VERTEX=1
export ANTHROPIC_VERTEX_PROJECT_ID="your-project-id"
./ccbox --with-gcloud
```
Google Cloud credentials are mounted read-only from `~/.config/gcloud` when `--with-gcloud` is passed.

## Kubernetes / OpenShift

The launchers also run inside a long-lived pod (`docs/kubernetes.md`): the pod is the "host" (home directory on an RWX PVC, repos under `~/repos/<repo>`), the launchers use the Apptainer runtime backend (`CODEBOX_RUNTIME=apptainer` set in the pod image) and run the harness from a SIF converted from the regular image on first use. Pod requirements: the `codebox-apptainer` SCC (seccomp unconfined, UID 1000, no capabilities), the `/dev/fuse` CRI-O annotation, no `hostUsers: false`, a node-local `/scratch` emptyDir for SIF conversion and per-session `/tmp`. `--with-firewall` is refused there; `k8s/gen-egress-firewall.sh` produces the namespace-level equivalent. Credentials live on the PVC like on a host; env-var secrets come from an optional `codebox-env` Secret.

## CI/CD

- `.github/workflows/release.yml` runs on pushes to main touching image/launcher files (plus a weekly schedule and a manual "rebuild all" dispatch). The weekly run (or a dispatch with `bump_versions`) first bumps the version pin files to the latest upstream releases (npm `latest` dist-tags, GitHub latest release for Oh My Pi), commits them to main with the `BUMP_DEPLOY_KEY` deploy key (the only actor that can bypass the PR ruleset on a personal repo; `[skip ci]` on that commit) and builds from that commit in the same run, so bumped harnesses get plain `{box}-v{version}` releases. It detects which harnesses are affected: a version-file bump releases that harness as `{box}-v{version}`; a change to shared files (`Dockerfile`, `Dockerfile.base`, os-packages.txt, common firewall list, init-firewall.sh, `lib/`) rebuilds all harnesses as `{box}-v{version}-N`; a change to a harness-specific file (launcher, firewall overlay) rebuilds only that harness. If at least one harness needs a build, the base image is built first (once, skipped when its content tag already exists), then each harness builds in its own independent job (`fail-fast: false`).
- `.github/workflows/build-base.yml` is the reusable base build: it computes the base content tag, skips if that tag exists in `quay.io/guimou/codebox-base` (unless forced), otherwise builds `Dockerfile.base` and pushes `{tag}` and `latest`.
- `.github/workflows/tests.yml` runs shellcheck and the launcher golden test (`tests/render-test.sh`) on pull requests and on pushes touching launcher files.
- `.github/workflows/build-pod.yml` builds `k8s/Containerfile` and pushes `quay.io/guimou/codebox-pod` (`latest` + commit SHA) when the pod image inputs or the launchers change on main.
- `.github/workflows/build-and-push.yml` is the reusable per-harness build (also manually dispatchable with a `harness` input). It builds `Dockerfile` from the given base tag, pushes the image tagged `{version}`, `latest`, and the commit SHA, and, when given a `git_tag`, creates that git tag and GitHub Release in the same job.

## Architecture

- **Registries**: `quay.io/guimou/ccbox`, `quay.io/guimou/ocbox`, `quay.io/guimou/qcbox`, `quay.io/guimou/cxbox`, `quay.io/guimou/ompbox` (CI/CD published), built on `quay.io/guimou/codebox-base`
- **Base**: `quay.io/guimou/codebox-base` (built from `quay.io/fedora/fedora:44`)
- **User**: `coder` (UID 1000) for `--userns=keep-id` compatibility
- **PID 1**: `--init` runs catatonit as PID 1 to reap orphaned processes (Podman backend; Apptainer's `--pid` starts its own shim init)
- **Mounts**:
  - Current directory → `/workspace`
  - Global settings (shared; `--settings <name>` swaps in `~/.claude/settings-<name>.json` as `settings.json`): `~/.claude/{settings.json,settings.local.json,keybindings.json,CLAUDE.md,statsig,hooks,commands,skills,agents,rules}`
  - Project data (isolated): `~/.claude/ccbox-projects/{project}_{hash}/` → session data, history, todos, plugins
  - `~/.claude.json` → `/home/coder/.claude.json`
  - `~/.claude/.credentials.json` → `/home/coder/.claude/.credentials.json` (read-write, only with `--with-credentials`)
  - `~/.local/share/opencode/auth.json` → `/home/coder/.local/share/opencode/auth.json` (read-write, only with `ocbox --with-credentials`)
  - `~/.qwen/oauth_creds.json` → `/home/coder/.qwen/oauth_creds.json` (read-write, only with `qcbox --with-credentials`)
  - `~/.codex/auth.json` → `/home/coder/.codex/auth.json` (read-write, only with `cxbox --with-credentials`)
  - `~/.omp/.env` and `~/.omp/agent/.env` → same paths under `/home/coder/.omp/` (read-only, only with `ompbox --with-credentials`)
  - `~/.config/gcloud` → `/home/coder/.config/gcloud` (read-only, only with `--with-gcloud`)
  - `~/.gitconfig` → `/home/coder/.gitconfig` (read-only, only with `--with-gitconfig`)
  - any host directory → the given absolute container path (read-write, or `ro`; only with `--mount HOST:CONTAINER[:ro]`, repeatable)
  - npm global prefix → `/home/coder/.npm-global` (read-only, auto-detected)
  - Clipboard: the Wayland/X11 socket (read-only), or with SELinux enforcing the clipboard bridge directory → `/run/codebox-clipboard` plus its shim → `/usr/local/bin/wl-paste` and `/usr/local/bin/wl-copy`
  - PulseAudio socket (for audio support)
  - `/etc/localtime` (for timezone sync)
- **SELinux**: Uses `:z` volume labels for shared relabeling (supports multi-session)
- **Logging**: Podman runs with `--log-driver=none` so the TUI output never reaches the journal (`podman logs` is empty)
- **Firewall**: Optional, requires `NET_ADMIN` and `NET_RAW` capabilities
- **Memory budget**: Podman sessions of all launchers run in one shared systemd user slice (`codebox.slice` via `--cgroup-parent`), generated by `setup_memory_budget` in `lib/box-common.sh` from `CODEBOX_MEMORY_MAX` (default `80%`, `off` disables) / `CODEBOX_MEMORY_HIGH` (default 90% of max) / `CODEBOX_MEMORY_SWAP_MAX` (default `2G`) / `CODEBOX_SLICE`; each session also gets `--memory` from `CODEBOX_MEMORY_SESSION_MAX` (default half of the max, or of an explicit `CODEBOX_MEMORY_HIGH`; `infinity` for none; percentages resolved against `/proc/meminfo`), below `MemoryHigh` by default so a runaway session is OOM-killed in its own container instead of pushing the slice into pressure, where `systemd-oomd` kills whole containers, including other sessions'; `--no-memory-limit` opts one session out. Skipped with a warning when cgroup v2, a delegated systemd user session or the systemd cgroup manager is missing; not used by the Apptainer backend (the pod limit applies)
- **Project Isolation**: Each project gets its own history and session data (`~/.claude/ccbox-projects/` for ccbox, `~/.local/share/ocbox-projects/` for ocbox, `~/.qwen/qcbox-projects/` for qcbox, `~/.codex/cxbox-projects/` for cxbox, `~/.omp/ompbox-projects/` for ompbox)
- **Multi-Session**: Multiple sessions can run simultaneously per project, each with a unique container name (`{box}-{project}-{hash}-{session-id}`), also set inside the container as `CODEBOX_SESSION` (both runtimes)
- **Per-harness mounts**: the mounts listed above are ccbox's (`.credentials.json` is opt-in via `ccbox --with-credentials`). ocbox mounts `~/.config/opencode` (shared config), a per-project data dir as `~/.local/share/opencode`, and a shared `~/.cache/opencode`; the shared `auth.json` is opt-in via `ocbox --with-credentials` (mounted on top of the per-project data dir). qcbox mounts shared `~/.qwen/{settings.json,QWEN.md}` plus per-project `projects/` (chat transcripts, enables `qwen --resume`), `tmp/`, and `file-history/` dirs; `oauth_creds.json` is opt-in via `qcbox --with-credentials`. cxbox mounts a per-project data dir as the entire `~/.codex` (sessions, state DB, memories, goals) and copies the shared `config.toml` into it at launch (refreshed whenever the host file changed; not bind-mounted because Codex saves config edits via rename, which fails on a file mount); `auth.json` is opt-in via `cxbox --with-credentials` (mounted on top of the per-project data dir). ompbox mounts a per-project agent dir as `~/.omp/agent` (agent.db, sessions, blobs, history, plus a `config.yml` copy seeded and refreshed from the shared file like cxbox's `config.toml`), bind-mounts the shared config directories (`commands rules prompts instructions skills hooks tools extensions`) read-write from the host `~/.omp/agent`, and bind-mounts the shared config files (`SYSTEM.md APPEND_SYSTEM.md RULES.md TITLE_SYSTEM.md AGENTS.md models.yml mcp.json keybindings.json`) read-only when present on the host; `~/.omp/.env` and `~/.omp/agent/.env` are opt-in via `ompbox --with-credentials` (both read-only). `ompbox --profile <name>` selects a host-side account profile from `~/.omp/profiles/<name>/` shared across projects: its `config.yml` becomes the source of the per-project config copy (per-profile sync snapshot; profile switches replace the in-container copy), and its `.env`/`models.yml`, when present, replace the shared `agent/.env`/`models.yml` mounts for that run (see docs/usage.md "Account Profiles"). Workspace, credentials (`--with-credentials`, per harness), gcloud (opt-in `--with-gcloud`), gitconfig (opt-in `--with-gitconfig`), extra directories (opt-in `--mount`), clipboard, audio, timezone, npm-global, and GitHub token mounts are common to all launchers (handled by `lib/box-common.sh` and the harness wrappers).
- **Credentials / what actually reaches the container**: `--with-credentials` controls **only** the dedicated credential store file. The main config is **always** mounted, so any key stored there (an `"env"` block or a provider `apiKey`/`envKey`) is passed regardless of the flag. Each launcher also forwards host env vars matching its prefix list (see `ENV_PASSTHROUGH_REGEX` in each wrapper): ccbox `ANTHROPIC_*`/`CLAUDE_CODE_*`/`CLAUDE_AX_*`/`CLAUDE_ENABLE_*`/`CLAUDE_AUTOCOMPACT_*`, ocbox `OPENCODE_*`/`ANTHROPIC_*`/`OPENAI_*`/`OPENROUTER_*`/`GEMINI_*`/`GOOGLE_*`/`AZURE_*`/`DEEPSEEK_*`/`MISTRAL_*`/`XAI_*`/`GROQ_*`, qcbox `QWEN_*`/`OPENAI_*`/`DASHSCOPE_*`/`BAILIAN_*`/`MODELSCOPE_*`/`OPENROUTER_*`/`ANTHROPIC_*`/`GEMINI_*`/`GOOGLE_*`, cxbox `CODEX_*`/`OPENAI_*`/`OPENROUTER_*`/`ANTHROPIC_*`/`GEMINI_*`/`GOOGLE_*`/`AZURE_*`/`DEEPSEEK_*`/`MISTRAL_*`/`XAI_*`/`GROQ_*`, ompbox `OMP_*`/`PI_*` (except the state-relocating `PI_CODING_AGENT_DIR`/`PI_CONFIG_DIR`/`PI_CONFIG_FILES`/`PI_PROFILE`/`OMP_PROFILE`/`PI_INSTALL_DIR`)/`ANTHROPIC_*`/`OPENAI_*`/`OPENROUTER_*`/`GEMINI_*`/`GOOGLE_*`/`AZURE_*`/`DEEPSEEK_*`/`MISTRAL_*`/`XAI_*`/`GROQ_*`/`QWEN_*`/`DASHSCOPE_*`/`COPILOT_*`, plus specific vars (e.g. `AWS_*`). So a container is only credential-free if *neither* the always-mounted config *nor* a forwarded env var carries a key. Per-project overrides that stay out of the shared home dir: ccbox `.claude/settings{,.local}.json`, ocbox `opencode.json` in the project root, qcbox `.qwen/settings.json` + `.qwen/.env` in the project, cxbox `AGENTS.md` in the project root (via the workspace mount), ompbox `.omp/` in the project root plus `AGENTS.md`. Full per-launcher tables live in `docs/usage.md` (API Provider Configuration + Credentials) and `docs/architecture.md` (Per-Harness Mounts).

## Clipboard Support

Image pasting (CTRL+V) is enabled by default. The container mounts display sockets to access the host clipboard:
- **Wayland**: Mounts `$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY` (read-only)
- **X11**: Mounts `/tmp/.X11-unix` and `~/.Xauthority` (read-only)

With SELinux enforcing, the display socket is not wired at all (`selinux_enforcing` in `lib/box-common.sh`): a confined container cannot connect to it. The clipboard goes through the clipboard bridge instead (`clipboard_bridge_*` in `lib/box-common.sh`): a host helper process started by the launcher runs the host's `wl-paste`/`wl-copy` (or `xclip`) on request, talking to a shim mounted as `/usr/local/bin/wl-paste` and `/usr/local/bin/wl-copy` through a FIFO and files in `$XDG_RUNTIME_DIR/codebox-clipboard/<container name>/shared` (mounted at `/run/codebox-clipboard`). `WAYLAND_DISPLAY=codebox-clipboard-bridge` (not a socket) is set in the container because harnesses only use `wl-copy`/`wl-paste --primary` for selection copy and middle-click paste when it is set; without the shims they would fail instead of working. The bridge carries clipboard images (read), the selection (write to clipboard and primary, read of primary), and refuses reads of the regular clipboard text. The local source requires `wl-clipboard` (or `xclip`) on the host. For sessions used over SSH, the helper first asks a clipboard socket forwarded from the user's machine (`$XDG_RUNTIME_DIR/codebox-clipboard-ssh.sock`, `CODEBOX_CLIPBOARD_SOCKET` overrides; needs `python3` on the host), served there by `integrations/clipboard-ssh/` (socket-activated `codebox-clipboard-serve`); the source is chosen per paste. The bridge is also set up when that socket answers at launch or the host has no display. Setup is documented in docs/usage.md "Pasting Images over SSH".

To disable clipboard access: `./ccbox --no-clipboard`

**Note**: Clipboard image pasting in containers has known limitations. If CTRL+V doesn't work, use file paths instead (e.g., paste `/path/to/image.png`).

## npm Global Packages

Global npm packages (like `typescript-language-server`) are auto-detected and mounted read-only from the host: **install on host, use in container**.

### Setup
Configure npm to use a user-local prefix (required for non-system installations):
```bash
# On host (one-time setup)
npm config set prefix ~/.npm-global
export PATH="$HOME/.npm-global/bin:$PATH"  # Add to ~/.bashrc

# Install packages globally
npm install -g typescript-language-server
```

### Usage
The container auto-detects `npm config get prefix` and mounts it if it's a user directory:
```bash
./ccbox  # Auto-detects ~/.npm-global

# Or specify explicitly
./ccbox --npm-global /custom/npm/prefix
```

### Security
- Mounted **read-only**: `npm install -g` inside the container will fail
- System directories (`/usr`, `/usr/local`) are never mounted
- Only user-local prefixes (like `~/.npm-global`) are mounted

## GitHub Authentication

No GitHub token reaches the container unless a flag asks for it (`add_github_token` in `lib/box-common.sh`):

```bash
./ccbox                              # No GitHub token (default)
./ccbox --with-github-app            # GitHub App bot identity, token limited to the origin repository
./ccbox --with-github-app=reviewer   # Another App, by directory name
./ccbox --with-project-pat           # PAT saved in ./.codebox/github-token
./ccbox --with-personal-token        # Your own token, from the host's gh CLI
./ccbox --github-token "ghp_xxx"     # Use specific token
./ccbox --no-github                  # Overrides the flags above
```

- The token is passed as `GH_TOKEN` and `GITHUB_TOKEN`; `gh` and Git HTTPS operations use it. The image's Git credential helper is scoped to GitHub hosts.
- The token flags are mutually exclusive.
- `--with-github-app` (`setup_github_app` and the `github_app_*` functions) uses the App in `~/.config/codebox/github-apps/{<owner>/<repo>/,<owner>/,}<launcher or name>/` (`client-id`, `private-key.pem`; the most specific directory wins). A host helper creates the one-hour installation token with `openssl` + `curl`, renews it and revokes it at the end of the session. The container gets a read-only `/run/codebox-github` (token file, commit hook) and a `gh` wrapper at `/usr/local/bin/gh`; Git is configured through `GIT_CONFIG_*` variables (credential helper, bot identity, co-author hook). `GH_TOKEN` is not set in this mode, as it would go stale. The key must never be reachable from the container, and the repository is confirmed once per folder (`~/.config/codebox/github-repos/`) because the agent can edit `.git/config`. User guide: docs/github-app.md.
- `--with-project-pat` never falls back to another token. The agent can write to the workspace, so the file is untrusted: symlinks and content that is not a PAT are refused.
- No sensitive files are mounted (no `~/.ssh`, no `~/.config/gh`).
- Setup of the PAT and its file: docs/usage.md "GitHub Authentication".

## Agent Teams

Agent teams let you coordinate multiple Claude Code instances working in parallel. This feature is experimental and opt-in.

### Quick Start
```bash
# Enable agent teams with in-process mode (works in any terminal)
./ccbox --with-teams

# Enable agent teams with split-pane mode (each teammate gets a tmux pane)
./ccbox --with-teams --with-tmux
```

### How it works
- `--with-teams` sets `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1` inside the container
- `--with-tmux` starts claude inside a tmux session, enabling split-pane display for teammates
- Without `--with-tmux`, teammates run in-process mode (cycle with Shift+Down)
- tmux is pre-installed in the container image

### Git Worktrees
Teammates can use git worktrees to work on separate branches without conflicts. Worktrees are created under `/workspace/.claude/worktrees/` and are fully contained within the mounted workspace volume.

### Notes
- Split-pane mode requires `--with-tmux` because Ghostty (and some other terminals) don't support tmux auto-detection. Running inside tmux within the container bypasses this limitation.
- Agent teams use significantly more tokens than a single session. Start with 3-5 teammates.
- See the [Claude Code docs](https://code.claude.com/docs/en/agent-teams) for full usage details.

## License

Apache License 2.0
