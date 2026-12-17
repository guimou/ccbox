# Giving Agents Their Own GitHub Identity

With `--with-github-app`, an agent acts on GitHub as its own bot instead of as you. Commits, pull requests, issues, comments, reviews and merges show a name such as `jane-ccbox[bot]`, and you are credited as co-author on its commits.

- [How it works](#how-it-works)
- [Which Apps to create](#which-apps-to-create)
- [Create and install an App](#create-and-install-an-app)
- [Several accounts or organizations](#several-accounts-or-organizations)
- [Start a session](#start-a-session)
- [A separate reviewer](#a-separate-reviewer)
- [Protect your main branch](#protect-your-main-branch)
- [Limitations and caveats](#limitations-and-caveats)
- [Maintenance](#maintenance)
- [Troubleshooting](#troubleshooting)

If you only need to limit the agent to one repository, and do not mind it acting under your name, a [project PAT](usage.md#project-pat) is simpler.

## How it works

A GitHub App is an account for a program. It has its own name and permissions, and a private key that you keep on your machine.

1. At launch, the launcher uses the private key to ask GitHub for a token limited to **the repository you launched from**.
2. The agent works with that token. It never sees the private key.
3. The token lasts one hour. A helper on the host renews it every 45 minutes, and revokes it when the session ends.

**One App can safely serve many repositories.** Two different things decide what can be reached:

| | Decides | Covers |
|---|---|---|
| **Installation** | What the App could reach, for whoever holds its private key | Every repository you selected |
| **Session token** | What the agent can act on | Only the repository of that session |

So with one App installed on ten repositories, an agent started in project A cannot act on project B. Like anyone, it can still read public repositories.

## Which Apps to create

Start with **one App per harness** (`ccbox`, `ocbox`, ...), installed on all the repositories where you use it. The bot's name tells which harness acted, and the repository tells which project.

Create an additional App when you want:

| Need | App to add |
|---|---|
| An agent that approves PRs opened by the same harness | A [reviewer App](#a-separate-reviewer): an App cannot approve its own PRs |
| Agents in repositories of another account or organization | An App [in each of them](#several-accounts-or-organizations) |
| A different name or different permissions on one project | An App for that project |
| A private key that can only reach one project | An App for that project, installed only there |

**Choose a name that shows whose agent it is**, such as `jane-ccbox` or `jane-myproject-ccbox`. On PRs, comments, reviews and merges, other people see only that name. Names are unique across GitHub and limited to 34 characters. One account can own up to 100 Apps.

## Create and install an App

You need `git`, `curl` and `openssl` on the host, and a repository already on GitHub.

**Step 1. Open the form.** Go to [github.com/settings/apps/new](https://github.com/settings/apps/new). For repositories that belong to an organization, see [Organization repositories](#organization-repositories) first.

**Step 2. Fill it in.** Leave every field that is not listed here as it is.

| Field | Value |
|---|---|
| GitHub App name | Your bot's name, e.g. `jane-ccbox` |
| Homepage URL | Any URL, e.g. your GitHub profile |
| Webhook → Active | **Off** (it is on by default) |
| Where can this GitHub App be installed? | Only on this account |

**Step 3. Set the repository permissions,** in the same form:

| Permission | Access | Used for |
|---|---|---|
| Contents | Read and write | Cloning, pushing, branches, tags, releases, merging |
| Pull requests | Read and write | Opening, commenting on, reviewing and merging PRs |
| Issues | Read and write | Issues, comments, labels, milestones |
| Actions | Read-only | Workflow runs and their logs |
| Checks | Read-only | CI results on a PR |
| Commit statuses | Read-only | Results from external CI |
| Metadata | Read-only | Required, set automatically |

Leave everything else at **No access**, in particular:

- **Workflows**: with it, the agent can push a workflow written to read the repository's Actions secrets. Without it, GitHub refuses any push that changes `.github/workflows/`. This does not fully protect the secrets: see [Actions secrets](#actions-secrets).
- **Administration**: it can change the branch rules meant to limit the agent.
- **Secrets**, **Variables**, **Environments** and **Webhooks**.

**Step 4. Create the App,** then copy its **Client ID** from the page that opens. It starts with `Iv`. The *App ID* next to it is a different value.

**Step 5. Generate the key.** On the same page, under **Private keys**, click **Generate a private key**. A `.pem` file downloads.

**Step 6. Install the App.** Click **Install App** in the left menu, then **Install** next to your account. Choose **Only select repositories** and select the ones where this agent will work.

**Step 7. Save the credentials on the host.** Replace the client ID and the file name. The directory is named after the launcher:

```bash
d=~/.config/codebox/github-apps/ccbox
(umask 077; mkdir -p "$d")
echo 'Iv23xxxxxxxxxxxxxxxx' > "$d/client-id"
install -m 600 ~/Downloads/jane-ccbox.*.private-key.pem "$d/private-key.pem"
```

Then delete the downloaded file. Never put the key in a project folder: the agent could read it.

**Step 8. Check your Git identity.** It is used for the co-author line:

```bash
git config --global user.name
git config --global user.email
```

The email will be public in the commits. To keep yours private, use the noreply address shown in [github.com/settings/emails](https://github.com/settings/emails).

### An App for one project

Save its credentials in a directory that names the repository, written as in its GitHub URL:

```
~/.config/codebox/github-apps/<owner>/<repo>/<launcher>/
```

The launcher uses the first directory that exists:

1. `github-apps/<owner>/<repo>/ccbox/`: this repository
2. `github-apps/<owner>/ccbox/`: all the repositories of [this account or organization](#several-accounts-or-organizations)
3. `github-apps/ccbox/`: everything else

With `--with-github-app=<name>`, `<name>` replaces `ccbox` in these paths.

To use one App with several launchers, make one directory a symlink to the other. Link the directory, not the files in it: a symlinked private key is refused.

### Organization repositories

An App set to *Only on this account* can be installed only on the account that owns it. For an organization's repositories, either:

- create the App in the organization (its **Settings → Developer settings → GitHub Apps**), which an owner or an App manager can do; or
- set your App to *Any account* and have an organization owner approve the installation. This makes the App public: anyone can install it on their own repositories, which gives them no access to yours.

If neither is possible, use a [project PAT](usage.md#project-pat).

## Several accounts or organizations

GitHub lets an App be installed either only on the account that owns it, or on any account. There is no way to list the organizations allowed. To keep your Apps private, create them in each account or organization, and save them in a directory with its name, written as in its GitHub URLs:

```
~/.config/codebox/github-apps/
├── jane/
│   ├── coder/            client-id, private-key.pem
│   ├── reviewer/         client-id, private-key.pem
│   ├── ccbox -> coder
│   └── ocbox -> coder
└── acme/
    ├── coder/            client-id, private-key.pem
    ├── reviewer/         client-id, private-key.pem
    ├── ccbox -> coder
    └── ocbox -> coder
```

The owner is read from the `origin` remote, so the same commands work everywhere:

```bash
ccbox --with-github-app             # the coder App of the repository's owner
ccbox --with-github-app=reviewer    # its reviewer App
```

Here the launchers share one App per owner, through symlinks made with, for example:

```bash
ln -s coder ~/.config/codebox/github-apps/acme/ccbox
```

The bot's name then no longer tells which harness acted, and one harness cannot approve the PRs of another: use the [reviewer](#a-separate-reviewer) for that.

App names are unique across GitHub, so the Apps need different names there, such as `jane-coder` and `jane-acme-coder`. The directory names are independent of them.

## Start a session

From the project folder:

```bash
ccbox --with-github-app
```

The first time in a folder, the launcher asks you to confirm the repository, read from the `origin` remote:

```
Give agents in /home/jane/myproject access to the GitHub repository jane/myproject? [y/N]
```

The answer is saved on the host, in `~/.config/codebox/github-repos/`. The agent can edit the project's Git configuration, so if `origin` later points to another repository, the launch is refused instead of giving access to it. Each Git worktree is a separate folder and asks once.

The launch summary shows who the agent is:

```
[INFO] GitHub: jane-ccbox[bot] on jane/myproject (App from /home/jane/.config/codebox/github-apps/ccbox)
```

Inside the session, `git` and `gh` work without any login, and SSH remotes are used over HTTPS. The flag cannot be combined with the other token flags, and `--no-github` overrides it.

## A separate reviewer

GitHub does not let the author of a PR approve it, and that includes Apps. If one agent writes and another reviews, they need different Apps. Two different harnesses already have different ones, unless you made them share an App.

For two sessions of the same harness, create a second App (e.g. `jane-reviewer`) with the same settings, save it in `github-apps/reviewer/` (or `github-apps/<owner>/reviewer/`), and select it by name:

```bash
ccbox --with-github-app             # writes the code, opens the PR
ccbox --with-github-app=reviewer    # reviews, approves, merges
```

## Protect your main branch

Permissions cannot separate pushing to a branch from pushing to `main`, or opening a PR from merging it. Branch rules do. In the repository, under **Settings → Rules → Rulesets**, create a branch ruleset:

- Enforcement status: **Active**
- Target branches: the default branch
- Bypass list: do not add your Apps
- **Require a pull request before merging**, with at least 1 approval

An approval from a second App counts. With an author and a reviewer agent, **code can reach `main` without any human looking at it**. To stay in the loop, also turn on **Require review from Code Owners** and list yourself in a `CODEOWNERS` file on `main`:

```
* @your-login
```

Rulesets on private repositories require a paid GitHub plan. Without one, nothing stops an agent with write access from pushing to `main`.

### Actions secrets

An agent that can push can still influence your **existing** workflows. They run code from the branch (build scripts, tests, `package.json`), with whatever secrets they use. If your workflows use sensitive secrets, such as deployment or registry credentials:

- Put those secrets in an [environment](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/manage-environments) limited to the default branch, or that requires your approval.
- If pushing a tag starts a release, add a **tag** ruleset that restricts tag creation. The branch ruleset above does not cover tags.

## Limitations and caveats

**Identity**

- The co-author line exists only on commits. PRs, issues, comments, reviews and merges show only the bot.
- All sessions using the same App have the same identity, and share its API rate limit.
- The bot's commits are not signed, so they have no *Verified* badge. A rule that requires signed commits blocks them, except when GitHub creates the commit itself (squash merge).
- Commits by other authors that the agent replays (rebase, cherry-pick) keep their author and get no co-author line. Commits made by `git revert` do not get one either.
- The co-author line is added by a Git hook that needs Git 2.54 or later in the container. An old image may not have it: check your first commit.

**Access**

- A session covers one repository. Private submodules, private dependencies on GitHub, and opening a PR from your fork to the original repository do not work, unless the token's repository is the one concerned.
- Gists, and commands about the "current user" such as `gh api user`, do not work with App tokens.
- Tools that read only the `GH_TOKEN` or `GITHUB_TOKEN` variable, such as some MCP servers, get no token: a value set at launch would stop working after an hour. A tool that can run a command or read a file can use `/run/codebox-github/token`.
- Use `gh` from the `PATH`. Calling `/usr/bin/gh` directly skips the wrapper that provides the token.
- Only github.com is supported, not GitHub Enterprise Server.

**Security**

- The agent can read its token and could leak it. It is limited to one repository, and works for one hour at most. When the session ends, the current token is revoked; the one before it may still work for up to 15 minutes.
- If the helper is killed (e.g. at shutdown), the token is not revoked but expires by itself.
- Whoever has the private key can act on every repository of the installation. Keep it out of backups and shared folders.
- The launch is refused when the key would be visible in the container, for example when launching from your home directory.
- The bot's name and commit author are a convenience for the reader, not a proof: an agent can write any author in a commit. What the token did (pushes, PRs, merges) is reliably recorded by GitHub under the App.

## Maintenance

| To do | How |
|---|---|
| Add a repository | App page → **Install App** → the gear icon → select it |
| Change permissions | App page → **Permissions & events**, then **accept the change** in the installation's page. Until then the old permissions apply |
| Replace the key | Generate a new key, replace `private-key.pem`, then delete the old key on the App page. Running sessions pick up the new key at the next renewal |
| A project moved or was renamed | Update `origin`, then delete the file named in the launch error |
| Cut an agent's access now | Suspend or uninstall the App in [github.com/settings/installations](https://github.com/settings/installations), or in the organization's **Settings → GitHub Apps** |

On Kubernetes, the pod is the host: save the credentials in the pod's home directory, in the same place.

## Troubleshooting

| Message | What to do |
|---|---|
| `no App found in ...` | Create one of the directories listed (step 7) |
| `does not hold a client ID` | You probably saved the App ID. Use the Client ID, which starts with `Iv` |
| `GitHub rejected the App` | The client ID and the key belong to different Apps, the key was deleted on GitHub, or the host's clock is wrong |
| `the App ... is not installed on ...` | Add the repository to the installation (step 6) |
| `this project was confirmed for ...` | `origin` changed. If you did it, delete the file named in the message. If not, find out why before launching again |
| `other users can read the private key` | Run the `chmod` command from the message |
| `the container would see the App's private key` | Launch from the project folder, or remove the `--mount` that contains the key |
| `needs 'openssl' on the host` | Install it (Fedora: `sudo dnf install openssl`) |
| `Resource not accessible by integration` (from `gh`) | The App lacks a permission, or you have not accepted a permission change |
| `refusing to allow a GitHub App to create or update workflow` | Expected: push workflow changes yourself |
