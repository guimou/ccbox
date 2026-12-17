# Usage

All five launchers (`ccbox`, `ocbox`, `qcbox`, `cxbox`, `ompbox`) share the same common flags; only the version flag and a few harness-specific options differ.

## Basics

```bash
# Run the harness in the current directory
ccbox            # Claude Code
ocbox            # OpenCode
qcbox            # Qwen Code
cxbox            # Codex CLI
ompbox           # Oh My Pi

# Use a specific harness version (if a container build exists for it)
ccbox --claude-version <version>
ocbox --opencode-version <version>
qcbox --qwen-version <version>
cxbox --codex-version <version>
ompbox --omp-version <version>

# Pass arguments directly to the harness CLI
ccbox -- --help
ccbox -- --version
ocbox -- run "explain this repo"
```

The container image is automatically pulled from `quay.io/guimou/{ccbox,ocbox,qcbox,cxbox,ompbox}` on first run. Unknown flags are passed through to the harness CLI.

## Common Flags

| Flag | Description |
|------|-------------|
| `--build` | Build the harness image locally on top of the base image (development, or Apple Silicon) |
| `--build-base` | Also build the base image locally from `Dockerfile.base` (implies `--build`) |
| `--shell` | Start an interactive bash shell instead of the harness CLI, with the exact same mounts and environment (troubleshooting) |
| `--local` | Use the locally-built image instead of pulling |
| `--with-firewall` | Restrict outbound network to an allowlist (Linux only) |
| `--no-clipboard` | Disable host clipboard/display access |
| `--with-github-app[=<name>]` / `--with-project-pat` / `--with-personal-token` / `--github-token <t>` / `--no-github` | Choose the GitHub token to pass (none by default, see [GitHub Authentication](#github-authentication)) |
| `--npm-global <dir>` | Explicit npm global prefix to mount (auto-detected otherwise) |
| `--with-gcloud` | Mount `~/.config/gcloud` read-only (Vertex AI, opt-in) |
| `--with-gitconfig` | Mount `~/.gitconfig` read-only (git identity, opt-in) |
| `--mount <host>:<container>[:ro]` | Bind-mount an extra host directory at an absolute container path; repeatable (see [Extra mounts](#extra-mounts)) |
| `--with-credentials` | Mount the harness credential file read-write (opt-in; see [Credentials](#credentials)) |
| `--list-sessions` | List active sessions for the current project |
| `--runtime <name>` | Container runtime: `podman` (default when installed) or `apptainer` (see [Runtimes](#runtimes)) |
| `--pull` | Apptainer only: convert the image to a SIF again even if one exists for this version |
| `--no-memory-limit` | Run this session outside the shared memory budget (see [Memory Budget](#memory-budget)) |
| `--install` | Show OS/shell-specific installation instructions |
| `--` | Everything after is passed to the harness CLI |

ccbox-only flags: `--with-teams`, `--with-tmux`, `--safe-mode`, `--settings <name>` (see [Settings Variants](#settings-variants-ccbox)). ompbox-only: `--profile <name>` (see [Account Profiles](#account-profiles-ompbox)). `--with-credentials` is available on all five launchers (see below).

## Account Profiles (ompbox)

```bash
ompbox --profile red        # use ~/.omp/profiles/red/config.yml as the config for this launch
ompbox --profile redfree    # switch accounts: same repo, different models/credentials
```

An account profile is a host-side directory under `~/.omp/profiles/<name>/`, shared across all projects:

- `config.yml` (required) — a full omp config (model roles, providers, fallbacks). It replaces `~/.omp/agent/config.yml` as the source for the per-project config copy, with its own change-tracking snapshot: launching with the same profile keeps in-container edits (until the host profile file changes), switching profiles replaces the per-project copy with the new profile's content.
- `.env` (optional) — replaces the `~/.omp/agent/.env` credential mount for this run (per-account dotenv API keys, still read-only). Without it, the shared credential mounts apply as usual (`--with-credentials`).
- `models.yml` (optional) — replaces the shared `~/.omp/agent/models.yml` mount for this run.

Sessions, `agent.db` (OAuth tokens, `/login`-saved keys, memories) always stay per-project: switching profiles changes which account/config the container uses, not where its state is stored. Profile names must match `[a-z0-9][a-z0-9._-]{0,63}`. A missing profile config is a hard error; the launcher prints how to create one. Note this is a config/credential overlay, not omp's native `--profile` state isolation (which does not persist inside the container, since `~/.omp` itself is not a mount point).

Typical shell aliases:

```bash
alias ompred='ompbox --profile red --with-gitconfig --with-credentials'
alias ompredfree='ompbox --profile redfree --with-gitconfig --with-credentials'
```

## Runtimes

The launchers can drive two container runtimes. The mounts, environment and isolation are the same; only the way the container is started differs.

| | `podman` | `apptainer` |
|---|---|---|
| Where | Your workstation (Linux, macOS) | A long-lived pod on Kubernetes/OpenShift, where the pod plays the role of the host (see [kubernetes.md](kubernetes.md)) |
| Selection | Default when `podman` is installed | `--runtime apptainer`, or `CODEBOX_RUNTIME=apptainer`, or automatic when only `apptainer` is installed |
| Image | Pulled from `quay.io/guimou/<box>:<version>` | The same image, converted once to `~/.codebox/sifs/<box>-<version>.sif` on first use (a few minutes) and reused. `--pull` re-converts (needed to refresh `latest`); `--local` refuses to convert. |
| `--build` / `--build-base` | Supported | Not available (build with Podman or CI, then let the launcher convert) |
| `--with-firewall` | Supported (Linux) | Refused: restrict egress at the pod or namespace level instead |
| Clipboard, audio, npm-global mount | Wired when the desktop has them | Not applicable (no desktop) |
| GitHub token, provider env vars, credential files, `--with-gcloud`, `--with-gitconfig`, `--mount` | Same on both | Same on both (env vars come from the pod environment, files from the pod's home directory) |
| `--list-sessions` | `podman ps` | Marker files under `~/.codebox/sessions` (stale ones are pruned when listing) |

Apptainer environment variables:

| Variable | Default | Purpose |
|---|---|---|
| `CODEBOX_RUNTIME` | unset | Runtime to use when `--runtime` is not given |
| `CODEBOX_STATE_DIR` | `~/.codebox` | Launcher state (session markers) |
| `CODEBOX_SIF_DIR` | `$CODEBOX_STATE_DIR/sifs` | SIF store; can be shared by several pods |
| `CODEBOX_SCRATCH_DIR` | unset | When set, a per-session directory under it is bound at `/tmp` inside the container, so large temporary writes go to disk instead of the RAM-backed writable overlay. Point it at a node-local volume. |
| `APPTAINER_TMPDIR` / `APPTAINER_CACHEDIR` | Apptainer defaults | Where the image-to-SIF conversion unpacks layers. Must be node-local disk, not a network filesystem. |

## Memory Budget

Coding agents (and the builds, test runs and browsers they start) can use a lot of memory, and several sessions at once can exhaust the host until the desktop freezes. With the Podman runtime on Linux, every session of every launcher (ccbox, ocbox, qcbox, cxbox, ompbox) therefore runs inside one systemd user slice, `codebox.slice`, that holds a **single memory budget shared by all of them**. When the agents together reach it, the kernel first slows them down (`MemoryHigh`), then OOM-kills a process inside the slice (`MemoryMax`). Your desktop, browser and system services stay outside the slice and keep running.

Each session also has **its own limit** inside that budget (half of it by default), so one runaway session is stopped before it can disturb the others: see [One session cannot take the others down](#one-session-cannot-take-the-others-down).

It is on by default. The defaults are percentages of physical RAM, so the same defaults fit any machine:

| Variable | Default | Meaning |
|---|---|---|
| `CODEBOX_MEMORY_MAX` | `80%` | Hard limit for all sessions together. `off` disables the budget. |
| `CODEBOX_MEMORY_HIGH` | 90% of the max | Throttling threshold: above it, the agents are slowed down and their memory reclaimed aggressively |
| `CODEBOX_MEMORY_SWAP_MAX` | `2G` | Swap the sessions may use together (`0` for none). Kept small on purpose: an agent swapping heavily (zram included) is what makes a host thrash. |
| `CODEBOX_MEMORY_SESSION_MAX` | half of the max (half of `CODEBOX_MEMORY_HIGH` when you set that one) | Hard limit for one session (`podman run --memory`). `infinity` removes it. |
| `CODEBOX_SLICE` | `codebox.slice` | Slice name |

Sizes use systemd syntax: a number with an optional `K`/`M`/`G`/`T` suffix, a percentage of RAM (not for the swap limit), or `infinity`.

Set them per machine, for example in `~/.bashrc`:

```bash
# 32 GB laptop: keep ~8 GB for the desktop
export CODEBOX_MEMORY_MAX=24G

# 64 GB workstation
export CODEBOX_MEMORY_MAX=52G
export CODEBOX_MEMORY_SWAP_MAX=4G
```

How it works:

- The launcher writes `~/.config/systemd/user/codebox.slice` from these variables and reloads the user manager when the content changed (and updates a running slice live), then starts the container with `--cgroup-parent=codebox.slice`. Configure it through the variables, not by editing the file: the next launch would rewrite it.
- The slice is shared, so the values from the most recent launch apply to all running sessions. Keep the variables in your shell profile so every launch agrees.
- A single session can use up to `CODEBOX_MEMORY_SESSION_MAX`. When it gets there, the kernel kills a process inside that session's container (usually its biggest child: a build, a test run, a browser; the agent itself if it is the biggest), and the other sessions keep running.
- `ccbox --no-memory-limit` (or `CODEBOX_MEMORY_MAX=off`) runs a session outside the budget.
- Requirements, checked at launch: Linux with cgroup v2, a systemd user session with the memory controller delegated to it, and Podman using the `systemd` cgroup manager (all defaults on Fedora). If one is missing, the launcher warns and starts without a budget and without the per-session limit. macOS (Podman machine) and the Apptainer runtime are not covered; in a pod, the pod's own memory limit plays this role.

### One session cannot take the others down

The shared budget alone does not protect the sessions from each other. Above `MemoryHigh` the kernel throttles the whole slice instead of killing anything, and on a host running `systemd-oomd` (the default on Fedora) that sustained memory pressure makes `systemd-oomd` kill a **whole container** in the slice after 20 seconds, and not necessarily the one using the memory. A single runaway process (a test run left behind in the background, for example) can this way end an idle session in another project, then its own.

The per-session limit prevents this: by default it sits below `MemoryHigh` (half of `CODEBOX_MEMORY_MAX`, against 90% for `MemoryHigh`; half of `CODEBOX_MEMORY_HIGH` when you set that one), so the runaway process reaches it first and is OOM-killed by the kernel inside its own container. Notes:

- A percentage is resolved against physical RAM at launch, as `podman run --memory` takes no percentages. The limit applies to sessions started after you change it; running sessions keep theirs.
- If you set it yourself, keep it below `MemoryHigh`, or it no longer comes first.
- Two sessions that both run away can still reach the shared budget together.
- If one session really needs more (a large build), raise it for that launch: `CODEBOX_MEMORY_SESSION_MAX=40G ccbox`.
- To see why a session disappeared: `journalctl -u systemd-oomd` (a container killed for memory pressure) and `journalctl -k | grep -i oom` (a process killed at a limit).

Check usage with `systemctl --user status codebox.slice` or `systemd-cgtop -m user.slice`. Both count the page cache of files the agents touched, most of which the kernel reclaims first under pressure, so they read higher than what the agents really hold.

If you run agents from the [Herdr app](https://herdr.dev), the [agent memory mod](../integrations/herdr-app-agent-memory/README.md) adds a panel listing each agent's working set against the budget, and a toast before the agents reach it.

## Extra Mounts

Only the project directory is mounted by default. When a workflow needs a second host directory, for example git worktrees kept outside the repository so that tools honouring `.gitignore` (such as the Claude Code LSP tool, which drops results in ignored paths) still see them, mount it explicitly:

```bash
mkdir -p ~/Dev/repos/my-project-worktrees
ccbox --mount ~/Dev/repos/my-project-worktrees:/worktrees
```

`--mount HOST:CONTAINER[:ro]` is repeatable. The container path must be absolute, the host path must be an existing directory (symlinks are resolved, like the workspace), and `ro` is the only option. The mount is read-write unless `ro` is given and gets the same SELinux relabeling as the workspace. The launcher refuses to start on a missing directory or a malformed spec.

## Sessions and Isolation

- Each project directory gets isolated history/session data, keyed by a hash of its path — two projects with the same name in different locations don't collide.
- You can run **multiple sessions simultaneously** in the same project. Each session gets a unique container name; project data is shared between them.
- Chat transcripts persist in the per-project data dir, so you can resume past conversations after a container exits: `ccbox -- --resume`, `ocbox -- --continue` (or `-c`), `qcbox -- --resume`, `cxbox -- resume`, `ompbox -- --continue` (or `ompbox -- --resume [id]`).
- See [architecture.md](architecture.md) for exactly what is mounted, shared, and isolated per harness.

## API Provider Configuration

### What is passed into the container

Every launcher always forwards the host environment variables matching its harness's prefix list (plus a few specific variables), and the shared harness config is always mounted — even without `--with-credentials`. What this means in practice:

| Launcher | Env var prefixes forwarded (from host) | Specific vars also forwarded | Always-mounted config that can carry credentials |
|----------|----------------------------------------|------------------------------|---------------------------------------------------|
| `ccbox` | `ANTHROPIC_*`, `CLAUDE_CODE_*`, `CLAUDE_AX_*`, `CLAUDE_ENABLE_*`, `CLAUDE_AUTOCOMPACT_*` | `AWS_REGION`, `AWS_PROFILE`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `AWS_BEARER_TOKEN_BEDROCK`, `OTEL_METRICS_EXPORTER`, `OTEL_LOG_*`, `OTEL_RESOURCE_ATTRIBUTES`, plus non-credential Claude-specific vars (`MAX_THINKING_TOKENS`, `MCP_TIMEOUT`, `NODE_OPTIONS`, `NO_COLOR`, …) | `~/.claude/settings.json`, `~/.claude/settings.local.json`, `~/.claude.json` |
| `ocbox` | `OPENCODE_*`, `ANTHROPIC_*`, `OPENAI_*`, `OPENROUTER_*`, `GEMINI_*`, `GOOGLE_*`, `AZURE_*`, `DEEPSEEK_*`, `MISTRAL_*`, `XAI_*`, `GROQ_*` | `AWS_REGION`, `AWS_PROFILE`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `AWS_BEARER_TOKEN_BEDROCK`, plus `NODE_OPTIONS`, `NO_COLOR`, `FORCE_COLOR` | the whole `~/.config/opencode/` directory (incl. `opencode.json`) |
| `qcbox` | `QWEN_*`, `OPENAI_*`, `DASHSCOPE_*`, `BAILIAN_*`, `MODELSCOPE_*`, `OPENROUTER_*`, `ANTHROPIC_*`, `GEMINI_*`, `GOOGLE_*` | `NODE_OPTIONS`, `NO_COLOR`, `FORCE_COLOR`, `NODE_EXTRA_CA_CERTS` (non-credential) | `~/.qwen/settings.json` (a home-level `~/.qwen/.env` is also mounted read-only if present) |
| `cxbox` | `CODEX_*`, `OPENAI_*`, `OPENROUTER_*`, `ANTHROPIC_*`, `GEMINI_*`, `GOOGLE_*`, `AZURE_*`, `DEEPSEEK_*`, `MISTRAL_*`, `XAI_*`, `GROQ_*` | `AWS_REGION`, `AWS_PROFILE`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `AWS_BEARER_TOKEN_BEDROCK`, plus `NODE_OPTIONS`, `NO_COLOR`, `FORCE_COLOR` | `~/.codex/config.toml` (copied into the per-project dir at launch; refreshed whenever the host file changed) |
| `ompbox` | `OMP_*`, `PI_*` (except `PI_CODING_AGENT_DIR`, `PI_CONFIG_DIR`, `PI_CONFIG_FILES`, `PI_PROFILE`, `OMP_PROFILE`, `PI_INSTALL_DIR` — these would relocate omp's state or override the baked config overlay), `ANTHROPIC_*`, `OPENAI_*`, `OPENROUTER_*`, `GEMINI_*`, `GOOGLE_*`, `AZURE_*`, `DEEPSEEK_*`, `MISTRAL_*`, `XAI_*`, `GROQ_*`, `QWEN_*`, `DASHSCOPE_*`, `COPILOT_*` | `AWS_REGION`, `AWS_PROFILE`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `AWS_BEARER_TOKEN_BEDROCK`, plus `NODE_OPTIONS`, `NO_COLOR`, `FORCE_COLOR`, `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS` | `~/.omp/agent/config.yml` (copied into the per-project dir at launch; refreshed whenever the host file changed) |

GitHub token injection (`GH_TOKEN`) is separate, opt-in, and works the same for all five (see [GitHub Authentication](#github-authentication)).

> **Consequence:** if your harness's main config file contains API keys (a `"env"` block or a provider definition with an `apiKey`/`envKey`), those files are mounted into the container **regardless of `--with-credentials`** — that flag only controls the separate OAuth/credential store file (see [Credentials](#credentials)). If that is not what you want, don't keep keys in the shared config: use a shell export (or per-project override below), or a file that is *not* mounted.

Set the appropriate variables on the host before launching — they are forwarded automatically:

**Direct Anthropic API:**

```bash
export ANTHROPIC_API_KEY="sk-ant-..."
ccbox
```

**Google Cloud Vertex AI:**

```bash
export CLAUDE_CODE_USE_VERTEX=1
export ANTHROPIC_VERTEX_PROJECT_ID="your-project-id"
ccbox --with-gcloud
```

The `--with-gcloud` flag mounts your gcloud credentials (`~/.config/gcloud`) read-only.

**AWS Bedrock:**

```bash
export CLAUDE_CODE_USE_BEDROCK=1
export AWS_REGION="us-east-1"
ccbox
```

**Per-project provider selection** — use shell aliases, inline variables, or [direnv](https://direnv.net/):

```bash
# Shell aliases in ~/.bashrc
alias ccbox-vertex='CLAUDE_CODE_USE_VERTEX=1 ANTHROPIC_VERTEX_PROJECT_ID="my-project" ccbox --with-gcloud'
alias ccbox-anthropic='ANTHROPIC_API_KEY="sk-ant-..." ccbox'

# Inline (no persistent state)
ANTHROPIC_API_KEY="sk-ant-..." ccbox

# direnv (.envrc in project directory — auto-sets vars on cd)
# echo 'export ANTHROPIC_API_KEY="sk-ant-..."' > .envrc && direnv allow
```

### How each harness reads the key

The forwarding above gets variables *into* the container; how the harness picks them up differs:

- **ccbox (Claude Code)** — reads standard env vars directly (`ANTHROPIC_API_KEY`, `CLAUDE_CODE_USE_VERTEX` + `ANTHROPIC_VERTEX_PROJECT_ID`, `CLAUDE_CODE_USE_BEDROCK` + `AWS_*`, …). The `"env"` block in any settings file is an ordinary settings level (see precedence below). Claude Code does **not** auto-load `.env` files.
- **ocbox (OpenCode)** — for built-in providers, the key comes from `auth.json` (via `/connect` — that's the file `--with-credentials` shares) *or* from the standard env var the provider declares, e.g. `ANTHROPIC_API_KEY` (Anthropic), `OPENAI_API_KEY` (OpenAI), `OPENROUTER_API_KEY`, `GEMINI_API_KEY`, `MISTRAL_API_KEY`, `GROQ_API_KEY`, `DEEPSEEK_API_KEY`, `XAI_API_KEY`, `AZURE_API_KEY` + `AZURE_RESOURCE_NAME` (Azure), `AWS_*` (Bedrock) — all covered by the forwarded prefixes. For **custom** providers, use substitution in the config instead: `"apiKey": "{env:MY_KEY}"`. OpenCode does **not** auto-load `.env` files.
- **qcbox (Qwen Code)** — reads the API key from the env var named by `envKey` in your `modelProviders` entry (or the auth type's default, e.g. `OPENAI_API_KEY`, `DASHSCOPE_API_KEY`). Priority: shell environment > auto-loaded `.env` file > `"env"` block in settings. Qwen Code auto-loads the **first** `.env` it finds walking up from the project root: `.qwen/.env`, then `.env` (fallback: `~/.qwen/.env`, `~/.env`) — only the first file is used, and it never overrides already-set variables.
- **cxbox (Codex CLI)** — with a ChatGPT account, sign in via `codex login` (the OAuth session lands in `auth.json`, the file `--with-credentials` shares). With an API key, set `OPENAI_API_KEY` (forwarded from the host) or put a `model_providers` entry in `~/.codex/config.toml`. Codex does **not** auto-load `.env` files; it reads env vars directly.
- **ompbox (Oh My Pi)** — for the 60+ built-in providers, `omp` reads the provider's standard env var directly (`ANTHROPIC_API_KEY`/`ANTHROPIC_OAUTH_TOKEN`, `OPENAI_API_KEY`, `GEMINI_API_KEY`/`GOOGLE_API_KEY`, `OPENROUTER_API_KEY`, `XAI_API_KEY`, `GROQ_API_KEY`, `MISTRAL_API_KEY`, `DEEPSEEK_API_KEY`, `QWEN_OAUTH_TOKEN`, `COPILOT_GITHUB_TOKEN`, `AZURE_*`, …), or a dotenv value from `~/.omp/.env` / `~/.omp/agent/.env` (mounted read-only with `--with-credentials`). OAuth via `/login <provider>` writes into the per-project `agent.db`, which is never shared across projects; headless environments can paste the callback URL instead (`/login <redirect-url>`).

### Per-project overrides (keep the shared config key-free)

Each project is mounted at `/workspace`, so a project-local config file lives inside the project and **overrides the shared global config** for sessions started there — without touching your `~/.claude/`, `~/.config/opencode/`, `~/.qwen/`, `~/.codex/`, or `~/.omp/` files:

| Launcher | Project-local override (lives in the project, read-write) |
|----------|-----------------------------------------------------------|
| `ccbox` | `.claude/settings.local.json` (you, this project) and `.claude/settings.json` (team-shared). Precedence: project local > project > user `~/.claude/settings.json`. |
| `ocbox` | `opencode.json` / `opencode.jsonc` in the project root (or nearest git root). Project config overrides global `~/.config/opencode/opencode.json` for conflicting keys. |
| `qcbox` | `.qwen/settings.json` in the project root (project settings override user settings), and/or a project `.qwen/.env` / `.env` for keys. |
| `cxbox` | `AGENTS.md` in the project root (or nearest git root) for per-project instructions; `codex.md` for memory. (The `model_providers`/key config itself is global `~/.codex/config.toml` — use a forwarded env var for per-project keys.) |
| `ompbox` | `.omp/` in the project root (config.yml, SYSTEM.md, skills/, …), plus `AGENTS.md` — `omp` also reads project-local `.env`, `.claude/`, and `.codex/`. |

Example — per-project key, shared config stays clean (ccbox, shown for the others by analogy):

```json
// .claude/settings.local.json in the project (gitignore it if it holds secrets)
{
  "env": { "ANTHROPIC_API_KEY": "sk-ant-..." }
}
```

```jsonc
// ocbox: opencode.json in the project
{
  "$schema": "https://opencode.ai/config.json",
  "provider": {
    "openai": {
      "options": { "apiKey": "{env:OPENAI_API_KEY}" }  // resolve from the forwarded env var
    }
  }
}
```

```bash
# qcbox: .qwen/.env in the project
export OPENAI_API_KEY="sk-..."
```

Note: because project-local files sit in the workspace, they are visible to whatever else works in the project — treat them accordingly (gitignore them if they hold secrets, or prefer the env-var route, which leaves no file behind).

## Pin a Version (for teams)

Each harness has its own version pin file in the repo directory: `CLAUDE_VERSION` (ccbox), `OPENCODE_VERSION` (ocbox), `QWENCODE_VERSION` (qcbox), `CODEX_VERSION` (cxbox), `OMP_VERSION` (ompbox):

```bash
echo "<version>" > ~/path/to/ccbox/CLAUDE_VERSION
```

This ensures everyone uses the same version. The `--claude-version` / `--opencode-version` / `--qwen-version` / `--codex-version` / `--omp-version` flags override the respective file.

Version pin files only exist in clone-based installs (the launcher looks for them next to its resolved location). With a flat install (scripts copied to `~/.local/bin`), the image tag defaults to `latest` — use the version flag to pin.

## GitHub Authentication

No GitHub token is passed to the container unless you ask for one:

```bash
ccbox                              # No GitHub token (default)
ccbox --with-github-app            # The agent's own bot identity, on this repository only
ccbox --with-project-pat           # PAT saved in ./.codebox/github-token
ccbox --with-personal-token        # Your own token, from the host's gh CLI
ccbox --github-token "ghp_xxx"     # A token given on the command line
```

Git HTTPS operations and `gh` commands then work inside the container. The token is passed as `GH_TOKEN` (and `GITHUB_TOKEN`), except with `--with-github-app`, where it changes during the session. Use only one of these flags at a time. `--no-github` overrides them all, e.g. to cancel a flag set in an alias.

> **Breaking change:** your personal token used to be passed by default. `--with-github` is gone: use `--with-personal-token` for the same access, or preferably one of the two options below.

### GitHub App

The agent acts as its own bot (e.g. `jane-ccbox[bot]`), with access to one repository, and you are credited as co-author on its commits. Choose this to tell the work of your agents from yours. It requires creating a GitHub App once per harness: see [Giving Agents Their Own GitHub Identity](github-app.md).

### Project PAT

The agent acts as you, with access to one repository instead of all of yours. This is the simplest setup.

1. Create a [fine-grained PAT](https://github.com/settings/personal-access-tokens/new) with an expiration date, *Only select repositories* set to this project, and the permissions **Contents** and **Pull requests** (read and write). Add **Issues** or **Workflows** if the agent needs them.
2. Save it in the folder you launch from:

   ```bash
   mkdir -p .codebox && echo '*' > .codebox/.gitignore
   (umask 077; read -rsp 'Token: ' t; echo "$t" > .codebox/github-token)
   ```

   The `.gitignore` makes the folder ignore itself, so the project's own `.gitignore` is untouched.
3. Launch with `--with-project-pat`.

The launch is refused when the file is missing, is a symlink, or does not hold a PAT (`github_pat_...` or `ghp_...`); there is no fallback to another token. The file is looked up only in the launch folder, not in its parents, so each Git worktree you launch from needs its own.

### Personal token

Run `gh auth login` once on the host, then launch with `--with-personal-token`. The agent can then do whatever that token allows, usually on every repository you can access.

**Security notes:**

- The agent can read whichever token it is given: limit what the token can do
- The private key of a GitHub App never enters the container
- No sensitive files are mounted (no `~/.ssh`, no `~/.config/gh`)
- Revoke PATs in GitHub Settings → Developer settings → Personal access tokens
- For extra security, combine with `--with-firewall`

## Credentials

There are **two different things** that can hold credentials, and only one of them is gated by a flag:

1. **The harness credential store file** — a dedicated file each harness writes for OAuth sessions / API keys. This is **not** mounted by default. This is the only thing `--with-credentials` controls.
2. **The shared config file(s)** — the main settings/config each launcher always mounts (ccbox `~/.claude/settings.json`, ocbox `~/.config/opencode/opencode.json`, qcbox `~/.qwen/settings.json`, cxbox `~/.codex/config.toml`, ompbox `~/.omp/agent/config.yml`, copied into the per-project dir at launch). If *you* put an API key inside one of these (an `"env"` block, or a provider's `apiKey`/`envKey`), that file travels into the container **with or without `--with-credentials`**, because the config must be mounted for the harness to behave correctly. This is a deliberate design trade-off: the config is always available, so any secret you store in it is always available too.

So: omitting `--with-credentials` does **not** guarantee a credential-free container — it only keeps the dedicated credential store file private. If you store keys in your main config, they are passed regardless. To keep the container free of a given key, don't put it in the shared config; use a forwarded environment variable (see [API Provider Configuration](#api-provider-configuration)) or a project-local override file that lives in the project, not in the shared home dir. Without any of these, plain API-key auth still needs nothing extra — provider keys are forwarded from the host environment automatically.

To share the harness's credential store file (API key or OAuth session, shared across projects), pass `--with-credentials` to any launcher:

```bash
ccbox --with-credentials   # mount ~/.claude/.credentials.json (API key or OAuth)
ocbox --with-credentials   # mount ~/.local/share/opencode/auth.json (provider credentials)
qcbox --with-credentials   # mount ~/.qwen/oauth_creds.json (Qwen OAuth)
cxbox --with-credentials   # mount ~/.codex/auth.json (API key or ChatGPT OAuth)
ompbox --with-credentials  # mount ~/.omp/.env and ~/.omp/agent/.env, read-only (dotenv API keys)
```

The file is mounted read-write, created (empty) on the host if it does not exist yet — except ompbox's, which are mounted read-only. Without the flag, the container uses its own empty credential file — so `claude /login` (ccbox), `opencode auth login` (ocbox), the `/auth` flow (qcbox), or `codex login` (cxbox) inside the container does not persist to the host.

ompbox is different: OAuth and `/login`-saved API keys live in the per-project `agent.db` (a SQLite database), not in a dotenv file, so `--with-credentials` cannot share them — `/login` (browser flow, or headless by pasting the callback URL) always stays local to the project it was run in. `--with-credentials` only shares dotenv-style keys placed in `~/.omp/.env` or `~/.omp/agent/.env`.

With `--profile <name>`, the profile's own `~/.omp/profiles/<name>/.env` replaces the `~/.omp/agent/.env` mount for that run (per-account dotenv keys), and the profile's `models.yml`, if present, replaces the shared one — see [Account Profiles](#account-profiles-ompbox).

## Firewall

```bash
ccbox --with-firewall
```

Restricts outbound connections to an allowlist baked into the image (GitHub, package registries, and the harness's own API endpoints). Linux only.

**Limitations:** web search, web fetch, and HTTP-based MCP servers do not work behind the firewall; stdio MCP servers do. See [architecture.md](architecture.md#firewall) for the allowlist details and [development.md](development.md) for adding domains.

## Clipboard Support

Image pasting (CTRL+V) requires display server access:

- **Linux/Wayland**: automatically detected via `$WAYLAND_DISPLAY`, falling back to `wayland-0` in `$XDG_RUNTIME_DIR` when the variable is unset or stale but the socket exists (shells started outside the graphical session, e.g. over SSH or from a daemon)
- **Linux/X11**: automatically detected via `$DISPLAY` and `/tmp/.X11-unix`
- **macOS**: requires [XQuartz](https://www.xquartz.org/) with "Allow connections from network clients" enabled
- **None found**: the launcher prints a `[WARN] No display server found` line and reports `Clipboard: unavailable` in the status, so a clipboard-blind session is never silent

- **SELinux enforcing (Fedora, RHEL)**: the display socket is **not** wired. SELinux denies a confined container any connection to the compositor or X server, so the socket would be mounted but dead. The clipboard goes through a **host bridge** instead: the launcher starts a small helper on the host that runs the host's `wl-paste`/`wl-copy` (`xclip` on X11) on request, and mounts shims for `wl-paste` and `wl-copy` in the container that ask it through a per-session directory (`$XDG_RUNTIME_DIR/codebox-clipboard/<session>`, removed when the session ends). `WAYLAND_DISPLAY` is set in the container to a name that is not a socket, only so that harnesses use those two commands. The container gets no display access. What the bridge carries:
  - **Images** of the clipboard (CTRL+V), read-only.
  - **The selection**: text selected in the harness is written to the host clipboard and primary selection, and the primary selection can be read back, so select + middle-click paste works in both directions (including text selected in another window). The terminal also still receives every copy (OSC 52).
  - **Not** the text of the regular clipboard (what CTRL+C or a password manager put there): that request is refused. Paste it with the terminal's own paste (CTRL+SHIFT+V).
  - It needs `wl-clipboard` (or `xclip` on X11) installed **on the host** (`sudo dnf install wl-clipboard`). Without it the launcher warns that this machine's clipboard cannot be read: middle-click then only pastes what was last selected in that session, and images can only come from an SSH-forwarded clipboard (below).
  - The bridge uses the clipboard of the machine running the launcher. When you work on that machine over SSH, see [Pasting Images over SSH](#pasting-images-over-ssh) to make it read the images of the machine you are typing on instead.

To disable clipboard access: `ccbox --no-clipboard`

**Note:** clipboard image pasting in containers has known limitations. If CTRL+V doesn't work, use file paths instead (e.g., paste `/path/to/image.png`).

## Pasting Images over SSH

When the launcher runs on a remote machine (plain `ssh`, or a terminal such as Herdr or Ghostty connected through it), the image you copied is on the clipboard of the machine in front of you, which the remote machine cannot see. Text is not affected: copies reach your local clipboard through the terminal (OSC 52), and you paste with the terminal's own paste. Middle-click pastes the remote machine's primary selection, or what was last selected in that session; the local primary selection is not forwarded.

For images, the clipboard bridge described above can ask your local machine, through a unix socket forwarded by SSH:

```
 local machine (laptop)                         remote machine
 ----------------------                         --------------
 clipboard                                      harness in the container: CTRL+V
   ^ wl-paste / xclip                             | wl-paste shim
 codebox-clipboard-serve                          v
   ^ $XDG_RUNTIME_DIR/codebox-clipboard.sock    bridge helper (started by the launcher)
   |                                              |
   +------------ ssh RemoteForward <--------------+ $XDG_RUNTIME_DIR/codebox-clipboard-ssh.sock
```

Only image types are served (`png`, `jpeg`, `gif`, `webp`, `bmp`): the local server refuses anything else, so clipboard text never leaves your machine this way.

### 1. Local machine: install the clipboard server

Requires Linux with systemd and `wl-clipboard` (`xclip` on X11). From a checkout of this repository:

```bash
sudo dnf install wl-clipboard
install -D -m 755 integrations/clipboard-ssh/codebox-clipboard-serve ~/.local/bin/codebox-clipboard-serve
install -D -m 644 -t ~/.config/systemd/user \
    integrations/clipboard-ssh/codebox-clipboard.socket \
    integrations/clipboard-ssh/codebox-clipboard@.service
systemctl --user daemon-reload
systemctl --user enable --now codebox-clipboard.socket
```

Nothing runs permanently: systemd listens on `$XDG_RUNTIME_DIR/codebox-clipboard.sock` (mode `0600`) and starts the script for the duration of one request. Check it with an image on the clipboard:

```bash
printf 'list\n' | python3 -c 'import socket,sys,os; s=socket.socket(socket.AF_UNIX); s.connect(os.environ["XDG_RUNTIME_DIR"]+"/codebox-clipboard.sock"); s.sendall(sys.stdin.buffer.read()); s.shutdown(1); print(s.makefile().read())'
# ok
# image/png
```

### 2. Local machine: forward the socket in `~/.ssh/config`

```
Host my-remote
    RemoteForward /run/user/REMOTE_UID/codebox-clipboard-ssh.sock /run/user/LOCAL_UID/codebox-clipboard.sock
```

`LOCAL_UID` is `id -u` on the local machine, `REMOTE_UID` is `id -u` on the remote one (the first path is where the socket appears on the remote machine: `$XDG_RUNTIME_DIR/codebox-clipboard-ssh.sock` there). Anything that connects with the system `ssh` and this host entry gets the forward, including terminals that open their remote sessions through it.

### 3. Remote machine: let `sshd` replace a stale socket

When a connection drops, the forwarded socket file stays behind and the next connection cannot create it again (`Warning: remote port forwarding failed for listen path ...`). Allow `sshd` to replace it, once, as root:

```bash
echo 'StreamLocalBindUnlink yes' | sudo tee /etc/ssh/sshd_config.d/50-codebox-clipboard.conf
sudo systemctl reload sshd
```

The remote machine also needs `python3` on the host (the bridge helper uses it to talk to the socket). Nothing has to be installed in the container image.

### 4. Use it

Reconnect, then start the launcher on the remote machine as usual. The status lines tell which sources the bridge has:

```
[INFO] Clipboard: host bridge: images (SSH-forwarded clipboard), selection and middle-click paste
```

Copy an image locally and press CTRL+V in the harness.

How the source is chosen:

- It is decided **for each paste**, not at launch: if something answers on the forwarded socket, the image comes from there; otherwise from the remote machine's own clipboard, when it has a display (and `wl-clipboard`/`xclip`). A session started at the remote machine's own desk and later attached over SSH, or the reverse, pastes from wherever you are connected from.
- A session started while no socket was forwarded still picks it up later, provided the bridge is active for that session: it is whenever SELinux is enforcing on the remote machine or the remote machine has no display. On a remote machine with a display and SELinux not enforcing, the display socket is wired directly instead (see above) unless the forwarded socket answers at launch, so connect first, then launch.
- With several SSH connections to the same remote machine, the last one to connect owns the socket.
- `CODEBOX_CLIPBOARD_SOCKET=/some/path` on the remote machine overrides the socket location.

Security: while you are connected, any process running as your user on the remote machine can fetch the **image** currently on your local clipboard (not text). Remove the `RemoteForward` line, or `systemctl --user disable --now codebox-clipboard.socket`, to turn it off. `--no-clipboard` disables the bridge for a session.

Troubleshooting:

- Status shows `images (host wl-paste)` only, or `images once a clipboard socket is forwarded over SSH`: nothing answers on the remote socket. Check `ls -l $XDG_RUNTIME_DIR/codebox-clipboard-ssh.sock` on the remote machine and run `ssh -v` to see whether the forward was refused (step 3).
- The socket answers but pasting does nothing: on the local machine, `journalctl --user -u 'codebox-clipboard@*'` shows the server's errors (typically a missing `wl-clipboard`).

## Agent Teams (ccbox only, experimental)

Agent teams let you coordinate multiple Claude Code instances working in parallel:

```bash
# In-process mode (works in any terminal; cycle teammates with Shift+Down)
ccbox --with-teams

# Split-pane mode (each teammate gets a tmux pane)
ccbox --with-teams --with-tmux
```

- `--with-teams` sets `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1` inside the container
- `--with-tmux` starts claude inside a tmux session (pre-installed in the image). This is required for split panes because some terminals (e.g. Ghostty) don't support tmux auto-detection.
- Teammates can use git worktrees under `/workspace/.claude/worktrees/`, fully contained within the mounted workspace.
- Agent teams use significantly more tokens than a single session. Start with 3-5 teammates. See the [Claude Code docs](https://code.claude.com/docs/en/agent-teams).

## Settings Variants (ccbox)

Keep alternative Claude Code user settings next to the default one and pick one at launch. `--settings <name>` mounts `~/.claude/settings-<name>.json` *as* `/home/coder/.claude/settings.json`, so Claude Code reads it as its normal user settings:

```bash
ccbox                      # ~/.claude/settings.json (default)
ccbox --settings redhat    # ~/.claude/settings-redhat.json, seen as settings.json
CCBOX_SETTINGS=redhat ccbox   # same, from the environment (the flag wins)
```

- The variant is per session: the same project can be open in two sessions with different settings at the same time. History, sessions, and credentials are still shared per project as usual.
- The file must already exist (create it by copying `settings.json`); a missing file or an invalid name stops the launch.
- It is mounted read-write, so settings Claude Code saves (e.g. enabled plugins, `/config`) go to the selected variant.
- Only `settings.json` is swapped. `settings.local.json`, project `.claude/settings*.json`, and managed settings apply as usual on top of it.

## Troubleshooting

```bash
# Start with all customizations disabled (ccbox only)
ccbox --safe-mode

# Print the full podman (or apptainer) command before execution
DEBUG=1 ccbox

# Memory used by all agent sessions, against the shared budget
systemctl --user status codebox.slice
```

## Playwright MCP Plugin (ccbox)

The container is pre-configured for the official [Playwright MCP plugin](https://github.com/anthropics/claude-plugins-official/tree/main/external_plugins/playwright): system Chromium is used instead of Playwright's bundled browser download, via environment variables (`PLAYWRIGHT_MCP_EXECUTABLE_PATH`, `PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH`).

If browser detection fails, pass the config file explicitly in your project's MCP config:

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

## Platform Notes

### Linux (x86_64)

Primary supported platform, full feature support: SELinux volume labeling, firewall restrictions, Wayland/X11 clipboard, PulseAudio.

### macOS (Apple Silicon)

Build a local ARM64 image to avoid x86 emulation:

```bash
ccbox --build          # Build native ARM64 images (the base is built natively too, since the published base is x86_64 only)
ccbox                  # Auto-detects and uses local image
```

Once a local `codebox-base:latest` exists, later `--build` runs of any harness reuse it; run `--build-base` to refresh it.

Differences from Linux:

- Firewall is not supported (requires Linux iptables)
- Clipboard access requires XQuartz
- SELinux labels are automatically omitted (not needed with virtiofs)
- Podman machine must be running (`podman machine start`)

**Memory:** Linux, 4GB RAM minimum; macOS, allocate at least 6GB RAM to the Podman VM.

## What's Included in the Images

Common development tools the harness can use directly or through skills and hooks:

| Category | Tools |
|----------|-------|
| **Editors & Terminal** | vim, nano, tmux |
| **Search** | ripgrep (`rg`), fd-find (`fd`), tree |
| **Languages** | Node.js (npm, pnpm, yarn), Python 3 (pip, virtualenv), uv/uvx |
| **LSP Servers** | typescript-language-server + typescript, pyright |
| **TS/JS Tools** | prettier, tsx |
| **Python Tools** | pytest (asyncio, cov), mypy, ruff, httpx |
| **Build** | make, cmake, gcc, g++, pkg-config |
| **Version Control** | git, gh (GitHub CLI) |
| **Code Quality** | ruff, ShellCheck, prettier |
| **Database Clients** | sqlite, psql, mysql, redis-cli |
| **DevOps** | helm, kubectl, ansible |
| **Browser** | chromium (headless, for Playwright MCP) |
| **Networking** | curl, openssh-clients, bind-utils |
| **Other** | graphviz, jq, yq, lsof, xclip, wl-clipboard |

### npm Global Packages

Global npm packages installed on the **host** are auto-detected and mounted read-only into the container:

```bash
# On host (one-time setup)
npm config set prefix ~/.npm-global
export PATH="$HOME/.npm-global/bin:$PATH"  # Add to ~/.bashrc

npm install -g some-tool
ccbox                          # Auto-detects ~/.npm-global
ccbox --npm-global /custom/dir # Or specify explicitly
```

Mounted read-only (`npm install -g` inside the container will fail); system directories (`/usr`, `/usr/local`) are never mounted.
