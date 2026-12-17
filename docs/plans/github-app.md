# Plan: agent identity with a GitHub App (`--with-github-app`)

Status: implemented on `feat/github-app`; checked on a real host on 2026-12-17 in a session longer than one hour: the token was renewed after 45 minutes, and Git and `gh` still worked once the first token had expired. Still to check: CI results, Apptainer. User guide: `docs/github-app.md`. Based on `main` at `479af80` (after `--with-project-pat`).

## Goal

The agent acts on GitHub as its own bot (`<app>[bot]`), not as the user:
commits, pushes, PRs, issues, comments and merges all show which agent did it.

- The session gets a token for one repository, renewed for as long as it runs.
- The App's private key never enters the container.
- The user can review and approve the agent's PRs, and the user's own ruleset
  bypass rights do not apply to the agent.

Not in scope: creating the App automatically, GitHub Enterprise hosts, several
repositories per session, signed commits.

## User experience

One-time setup, per App:

1. Create a private GitHub App (no webhook) with Contents, Pull requests and
   Issues read/write, and Actions, Checks and Commit statuses read. No
   Workflows, no Administration.
2. Install it on selected repositories only. A private App can only be
   installed on the account that owns it. For an organization's repositories,
   either the organization owns the App, or the App is public and an
   organization owner approves the installation. Otherwise, use the PAT.
3. Save its client ID and private key on the host:

       ~/.config/codebox/github-apps/ccbox/client-id
       ~/.config/codebox/github-apps/ccbox/private-key.pem    (mode 600)

Then, in a project: `ccbox --with-github-app`.

The flag is exclusive with the other token flags, and `--no-github` overrides
it.

### Which App is used

The launcher takes the first directory that exists:

1. `github-apps/<owner>/<repo>/<launcher>/`: this harness on this project
2. `github-apps/<owner>/<launcher>/`: this harness on the owner's other projects
   (added later: a private App only covers the account that owns it, so working
   with several organizations takes Apps in each)
3. `github-apps/<launcher>/`: this harness everywhere else

So a project gets its own bots by adding a directory, and the rest keep working
with the per-harness App. The lookup uses the repository rather than the folder
path, so all worktrees of a project share the same bots. To share an App
further, make a directory a symlink. The launch summary names the App in use.

Suggested App names: `<user>-<harness>` and `<user>-<project>-<harness>`, e.g.
`guimou-ccbox-claude`. The name is all that other people see on PRs, reviews and
merges, so it must say whose agent it is. Names are unique across GitHub and
limited to 34 characters, and one account can own at most 100 Apps.

A project App is installed on that project only. Even with its key, nothing else
is reachable, and its permissions can differ from other projects'.

### Reviewing agent

GitHub does not let the author of a PR approve it, and that applies to Apps too.
An agent that reviews and merges therefore needs a different App from the one
that opened the PR. With a different harness this is already the case. For the
same harness, `--with-github-app=<name>` uses the directory `<name>` instead of
the launcher's, in the same two places (e.g. `ccbox --with-github-app=reviewer`).

## How it works

    host                                              container
    private key -> JWT -> installation token
      helper loop, renews --> <run dir>/token  --ro-->  /run/codebox-github/token
                                                          ^ git credential helper
                                                          ^ gh wrapper

### 1. Host: mint

With `openssl` (RS256 signature) and `curl`, no new language or library:

- JWT: `iss` = client ID, `iat` = now - 60 s, `exp` = now + 9 min (GitHub's
  maximum is 10).
- `GET /repos/{owner}/{repo}/installation` gives the installation ID.
- `POST /app/installations/{id}/access_tokens` with `repositories: [repo]`.
  Without that field the token covers every repository of the installation.
  Permissions are not restated: the App's own settings are the limit.
- `GET /app`, then `GET /users/{slug}[bot]`, give the bot name and user ID.

JWTs and tokens go to `curl` through stdin, never in its arguments (visible in
`ps`). Tokens are treated as opaque: GitHub is moving to a longer
`ghs_APPID_JWT` format, so no length check.

Any failure at launch stops the launch with the reason (App not installed on
this repo, bad key, no network). There is no fallback to another token.

### 2. Host: renew

A background helper tied to the launcher's PID, as `clipboard_bridge_serve`
already does:

- Tokens last 1 hour. Wake up every 30 s, compare the wall clock, renew after
  45 min. One long `sleep` would be wrong after a laptop suspend.
- Write a temporary file in the same directory, then rename it.
- On failure, keep the current token and retry at the next wake-up.
- When the session ends, revoke the token (`DELETE /installation/token`) and
  remove the directory. If the helper is killed, the token expires by itself.

Run directory: `$XDG_RUNTIME_DIR/codebox-github/<container name>`, or
`${CODEBOX_STATE_DIR:-~/.codebox}/run/...` where there is no
`XDG_RUNTIME_DIR` (macOS, pods). Mode 700. Each session has its own token.

### 3. Container: use

Mount the *directory* read-only: a rename is not visible through a file mount.

**Git**, configured through `GIT_CONFIG_COUNT` / `GIT_CONFIG_KEY_n` /
`GIT_CONFIG_VALUE_n`:

- an empty `credential.https://github.com.helper`, to drop the configured
  ones, then one that reads the token file (same for `gist.github.com` only if
  gists turn out to work with App tokens; otherwise leave it out);
- `user.name` = `<app>[bot]`, `user.email` =
  `<id>+<app>[bot]@users.noreply.github.com`;
- `url.https://github.com/.insteadOf` = `git@github.com:` and
  `ssh://git@github.com/`, since there is no SSH key in the container.

This overrides a mounted host `~/.gitconfig` (`--with-gitconfig`), whose helper
is typically `/usr/bin/gh auth git-credential` and would bypass the wrapper.
It also needs no base image change. Checked in a scratch repository: helper
replacement, bot identity over both global and repository config, and the SSH
rewrite all work.

**Co-author.** Every commit gets `Co-authored-by: <user>`, with the name and
email from the host's Git configuration (refuse to launch if they are not set).
Do not rely on the agent's instructions for this: use a `prepare-commit-msg`
hook declared through the same variables (`hook.codebox.event`,
`hook.codebox.command`, Git 2.54 or later), running a small script mounted from
the host. Checked with Git 2.56: it runs alongside the repository's own hooks,
also with `core.hooksPath` set or `--no-verify`, covers merge commits, keeps
other co-authors and adds no duplicate on amend.

The email becomes public in the commits: use the GitHub noreply address if that
matters. Trailers exist only on commits. Issues, PRs, comments, reviews and
merges made on GitHub show only the bot, hence the naming rule above.

**gh**: a wrapper mounted at `/usr/local/bin/gh` that runs
`GH_TOKEN="$(cat /run/codebox-github/token)" exec /usr/bin/gh "$@"`.

`GH_TOKEN` and `GITHUB_TOKEN` are not set in the session: they would go stale
after an hour. Tools that only read those variables (some MCP servers) will not
work in this mode; document it.

Constraint: `BOX_SPEC` entries are split on `|`, so no value passed to
`add_env` may contain one.

## Security points

- **Which repository.** It comes from the `origin` remote, but `.git/config` is
  writable by the agent, which could point it at another repository of the
  installation and get a token for it at the next launch. So the first launch
  shows `owner/repo`, asks for confirmation, and records it on the host
  (`~/.config/codebox/github-repos/<project key>`). A later mismatch
  refuses to launch and names the file to delete if the change is legitimate.
- **Key exposure.** Refuse to launch if the key is readable by group or others,
  or if the workspace or a `--mount` contains the key directory (for example
  when launching from `$HOME`).
- **Token exposure.** The agent can read its token, as with a PAT. It is limited
  to one repository and one hour.
- **Merging** is still governed by the rulesets; do not add the Apps to the
  bypass list. If an agent does the reviews and merges, a required approval no
  longer means that a human looked at the change. Where that matters, require a
  code owner review: list the user in `CODEOWNERS`.

## Phases

0. **Trial by hand: done, go** (see "Trial results"). Two points remain, to
   check during implementation: reading the checks of a PR that has real CI
   runs, and whether Apptainer can bind `/usr/local/bin/gh` and
   `/run/codebox-github`, which do not exist in the SIF.
1. **Mint and launch**: flag, checks, repository pinning, JWT, token, mounts,
   Git settings, co-author hook, `gh` wrapper, launch summary (`GitHub: <app>[bot] on
   owner/repo`).
2. **Renewal and cleanup**: helper loop, revocation.
3. **Pod**: add `openssl` to `k8s/Containerfile`; the key lives on the PVC like
   the other credentials.
4. **Docs**: setup steps in `docs/usage.md`; `README.md`, `AGENTS.md`,
   `docs/architecture.md`, `docs/kubernetes.md`; permission table for both the
   App and the PAT.

Phases 1 and 2 ship together: without renewal the feature breaks after an hour.

Files: `lib/box-common.sh`, `tests/`, `k8s/Containerfile`, docs. The five
launchers and the image Dockerfiles do not change.

## Tests

- `tests/render-test.sh`: one Podman and one Apptainer scenario with a stub
  `curl` and a generated key; refusals for missing key, loose key mode,
  repository mismatch and combined token flags; project App preferred over the
  harness App, and the named App.
- `tests/github-app-test.sh`: the JWT signature verifies with the public key;
  the token is renewed (short interval through a variable); a failed renewal
  keeps the old token; the end of the session revokes it and removes the
  directory; commits carry the bot as author and the user as co-author; neither
  the key nor a token appears in `curl` arguments.
- By hand: a real session longer than one hour that pushes at the end.

## Decisions (2026-12-17)

- Identity is per harness and, where wanted, per project (see "Which App is
  used").
- Commits are authored by the bot, with the user as co-author.
- `--with-project-pat` stays.

## Trial results (2026-12-17)

On the public repository `guimou/app-trial`, with `guimou-ccbox` (author) and
`guimou-reviewer`, and a ruleset requiring a PR with one approval:

- The token is limited to the one repository, in the new long format (about 390
  characters).
- With the Git settings and `gh` wrapper above, the author App created a
  milestone, an issue, a branch (SSH remote rewritten to HTTPS) and a PR.
- Refused, as intended: push to `main`, approving its own PR, merging without
  approval, pushing a workflow file.
- The reviewer App's approval satisfied the ruleset, and it merged the PR. So
  with two Apps, agents can merge with no human involved.
- GitHub links the commit to the bot and the co-author to the user. Both survive
  a squash merge.
- Reading checks and workflow runs is allowed, but the repository had none.
- A revoked token is refused right away.
- Commits pushed by the bot are not signed ("unverified"). A ruleset that
  requires signed commits would block them.
