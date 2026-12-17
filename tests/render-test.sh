#!/bin/bash
# Golden test for the launcher engine: runs every launcher against a stub
# container runtime in a fixed, self-contained environment and compares the
# rendered command line (`podman run ...` or `apptainer exec ...`) with the
# recorded expectation.
#
#   tests/render-test.sh            # check against tests/golden/*.txt
#   tests/render-test.sh record     # (re)record the golden files
#
# No real container runtime, gh, or npm is needed: stubs on PATH answer the
# few calls the launchers make, and the `run` stub writes its arguments one
# per line to a file instead of starting anything.
#
# Normalization (so the output is stable across machines and runs):
#   - the temporary root directory is replaced by ROOT
#   - the per-run session id and the per-path project hash are replaced by
#     SESSION / HASH, and the image tag (from the version pin files) by TAG
#   - flag/value pairs before the image reference are sorted (the runtime
#     does not care about their order); the tail (image + command) is kept
#     verbatim, in order. For apptainer, the APPTAINERENV_* exports are
#     listed as `--env NAME=VALUE` pairs.
#   - when a scenario generates the shared memory budget slice unit, its
#     content and the systemctl calls made are appended after the command
# A scenario name starting with "!" is expected to fail before launching.

set -euo pipefail

TESTS_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$TESTS_DIR")"
GOLDEN_DIR="${TESTS_DIR}/golden"
MODE="${1:-check}"

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/codebox-render.XXXXXX")"
# The home first: a GitHub App helper still running must find its token gone
# before its stub curl is
trap 'rm -rf "${ROOT}/home"; rm -rf "$ROOT"' EXIT

FAKE_HOME="${ROOT}/home"
WORKSPACE="${ROOT}/repos/demo"
NPM_PREFIX="${ROOT}/npm-global"
STUBS="${ROOT}/stubs"
OUT="${ROOT}/out"
mkdir -p "$FAKE_HOME" "$WORKSPACE" "$NPM_PREFIX" "$STUBS" "$OUT" "${ROOT}/repos/demo-worktrees"

# Files the launchers detect on the host
touch "${FAKE_HOME}/.gitconfig" "${FAKE_HOME}/.claude.json"
mkdir -p "${FAKE_HOME}/.config/gcloud" "${FAKE_HOME}/.claude" "${FAKE_HOME}/.qwen"
touch "${FAKE_HOME}/.claude/status-line.sh" "${FAKE_HOME}/.claude/RULES.md" "${FAKE_HOME}/.qwen/.env"
echo '{}' > "${FAKE_HOME}/.claude/settings-redhat.json"
mkdir -p "${FAKE_HOME}/.omp/agent" && touch "${FAKE_HOME}/.omp/agent/AGENTS.md"
mkdir -p "${FAKE_HOME}/.omp/profiles/red" "${FAKE_HOME}/.omp/profiles/redfree"
printf 'startup:\n  checkUpdate: false\n' > "${FAKE_HOME}/.omp/profiles/red/config.yml"
printf 'provider_env: RED_ACCOUNT\n' > "${FAKE_HOME}/.omp/profiles/red/.env"
printf 'startup:\n  checkUpdate: false\n' > "${FAKE_HOME}/.omp/profiles/redfree/config.yml"
echo '{}' > "${FAKE_HOME}/.omp/profiles/redfree/models.yml"

# cgroup v2 tree with the memory controller delegated to the user session,
# so the shared memory budget applies (CODEBOX_CGROUP_ROOT points here)
CGROUP_ROOT="${ROOT}/cgroup"
USER_CG="${CGROUP_ROOT}/user.slice/user-$(id -u).slice/user@$(id -u).service"
mkdir -p "$USER_CG"
echo "cpuset cpu io memory hugetlb pids misc" > "${CGROUP_ROOT}/cgroup.controllers"
echo "cpu memory pids" > "${USER_CG}/cgroup.controllers"
SLICE_DIR="${FAKE_HOME}/.config/systemd/user"
# Fixed amount of RAM (64 GiB), so a per-session limit given as a percentage
# resolves to the same value on every machine (CODEBOX_MEMINFO points here)
MEMINFO="${ROOT}/meminfo"
echo "MemTotal:       67108864 kB" > "$MEMINFO"

# Wayland socket and selinuxfs trees for the clipboard scenarios
RUNTIME_DIR="${ROOT}/run"
mkdir -p "$RUNTIME_DIR" "${ROOT}/selinux-enforcing" "${ROOT}/selinux-permissive"
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "${RUNTIME_DIR}/wayland-0"
echo 1 > "${ROOT}/selinux-enforcing/enforce"
echo 0 > "${ROOT}/selinux-permissive/enforce"

# --- stubs ---------------------------------------------------------------

cat > "${STUBS}/podman" <<'EOF'
#!/bin/bash
case "$1" in
    pull)    exit 0 ;;
    image)   [[ "$3" == codebox-base:* ]] && exit 1; exit 0 ;;   # local harness image exists, no local base
    ps)      exit 0 ;;
    info)    echo "${STUB_CGROUP_MANAGER:-systemd}"; exit 0 ;;
    unshare) shift; exec "$@" ;;
    run)     shift; printf '%s\n' "$@" > "${RENDER_OUT}"; exit 0 ;;
    *)       echo "stub podman: unexpected '$1'" >&2; exit 99 ;;
esac
EOF

cat > "${STUBS}/apptainer" <<'EOF'
#!/bin/bash
case "$1" in
    pull)    touch "$3"; exit 0 ;;          # apptainer pull --force <file> <uri>
    exec)    shift
             { env | grep '^APPTAINERENV_' | sed 's/^APPTAINERENV_/--env\n/'
               printf '%s\n' "$@"; } > "${RENDER_OUT}"
             exit 0 ;;
    *)       echo "stub apptainer: unexpected '$1'" >&2; exit 99 ;;
esac
EOF

cat > "${STUBS}/systemctl" <<'EOF'
#!/bin/bash
[[ "$1" == --user ]] && shift
case "$1" in
    show-environment) exit 0 ;;
    is-active)        exit "${STUB_SLICE_ACTIVE:-3}" ;;
    daemon-reload|set-property) echo "systemctl --user $*" >> "${SYSTEMCTL_LOG}"; exit 0 ;;
    *) echo "stub systemctl: unexpected '$1'" >&2; exit 99 ;;
esac
EOF

cat > "${STUBS}/gh" <<'EOF'
#!/bin/bash
case "$1 $2" in
    "auth status") exit 0 ;;
    "auth token")  echo ghp_stubtoken ;;
    *) exit 1 ;;
esac
EOF

cat > "${STUBS}/npm" <<'EOF'
#!/bin/bash
[[ "$*" == "config get prefix" ]] && echo "${NPM_PREFIX}"
EOF

# GitHub App: a signature that is not checked here (see github-app-test.sh),
# and the API replies
printf '#!/bin/bash\necho signature\n' > "${STUBS}/openssl"
cat > "${STUBS}/curl" <<'EOF'
#!/bin/bash
cat > /dev/null
case "${*: -1}" in
    */app)                              echo '{"id": 1, "slug": "demo-bot", "owner": {"id": 9}}' ;;
    */repos/Acme/demo.js/installation)  echo '{"id": 42, "account": {"id": 9}}' ;;
    */app/installations/42/access_tokens) echo '{"token": "ghs_stub", "expires_at": "2030-01-01T00:00:00Z"}' ;;  # notsecret
    */users/demo-bot%5Bbot%5D)          echo '{"login": "demo-bot[bot]", "id": 77}' ;;
    */installation/token)               ;;
    *) echo '{"message": "Not Found"}'; exit 22 ;;
esac
EOF

# Host clipboard tool: its presence enables the clipboard image bridge
printf '#!/bin/bash\nexit 1\n' > "${STUBS}/wl-paste"

chmod +x "${STUBS}"/*

# Wrappers are invoked through symlinks in a bin dir, like a real install
BIN="${ROOT}/bin"
mkdir -p "$BIN"
for box in ccbox ocbox qcbox cxbox ompbox; do
    ln -s "${REPO_DIR}/${box}" "${BIN}/${box}"
done

# --- scenarios -------------------------------------------------------------
# name|launcher|args...

SCENARIOS=(
    "ccbox-default|ccbox|"
    "ccbox-all-opts|ccbox|--with-firewall --with-credentials --with-gcloud --with-gitconfig --no-clipboard --with-teams"
    "ccbox-tmux|ccbox|--with-teams --with-tmux"
    "ccbox-shell|ccbox|--shell --with-credentials"
    "ccbox-safe-mode-args|ccbox|--safe-mode -- --version"
    "ccbox-no-github|ccbox|--no-github --claude-version 1.2.3"
    "ccbox-project-pat|ccbox|--with-project-pat"
    "apptainer-project-pat|ccbox|--runtime apptainer --with-project-pat"
    "project-pat-no-gitignore|ccbox|--with-project-pat"
    "ccbox-personal-token|ccbox|--with-personal-token"
    "!project-pat-missing|ccbox|--with-project-pat"
    "!project-pat-invalid|ccbox|--with-project-pat"
    "!project-pat-symlink|ccbox|--with-project-pat"
    "!project-pat-symlink-dir|ccbox|--with-project-pat"
    "!github-conflict|ccbox|--with-project-pat --with-personal-token"
    # GitHub App: general App, App of the repository, named App
    "ccbox-github-app|ccbox|--with-github-app --with-gitconfig"
    "ocbox-github-app-repo|ocbox|--with-github-app"
    "ccbox-github-app-named|ccbox|--with-github-app=reviewer"
    "apptainer-github-app|ccbox|--runtime apptainer --with-github-app"
    "ccbox-github-app-off|ccbox|--with-github-app --no-github"
    "!github-app-missing|qcbox|--with-github-app"
    "!github-app-bad-name|ccbox|--with-github-app=../ccbox"
    "!github-app-app-id|ccbox|--with-github-app=appid"
    "!github-app-readable-key|ccbox|--with-github-app=loose"
    "!github-app-key-mounted|ccbox|--with-github-app --mount ROOT/home:/hosthome"
    "!github-app-not-confirmed|ccbox|--with-github-app"
    "!github-app-repo-changed|ccbox|--with-github-app"
    "!github-app-not-installed|ccbox|--with-github-app"
    "!github-app-not-github|ccbox|--with-github-app"
    "!github-app-no-identity|ccbox|--with-github-app"
    "!github-app-conflict|ccbox|--with-github-app --with-project-pat"
    "!with-github-removed|ccbox|--with-github"
    "ccbox-explicit|ccbox|--github-token ghp_explicit --npm-global ROOT/npm-global --local"
    "ccbox-mount|ccbox|--mount ROOT/repos/demo-worktrees:/worktrees --mount=ROOT/npm-global:/extra:ro"
    "!ccbox-mount-missing|ccbox|--mount ROOT/repos/nope:/worktrees"
    "!ccbox-mount-relative|ccbox|--mount ROOT/repos/demo-worktrees:worktrees"
    # settings variant: ~/.claude/settings-redhat.json mounted as settings.json
    "ccbox-settings|ccbox|--settings redhat"
    "ccbox-settings-env|ccbox|"
    "!ccbox-settings-missing|ccbox|--settings nope"
    "!ccbox-settings-invalid|ccbox|--settings=../x"
    "ocbox-default|ocbox|"
    "ocbox-all-opts|ocbox|--with-firewall --with-credentials --with-gcloud --with-gitconfig"
    "ocbox-args|ocbox|-- --version"
    "qcbox-default|qcbox|"
    "qcbox-all-opts|qcbox|--with-firewall --with-credentials --with-gcloud --with-gitconfig --shell"
    "cxbox-default|cxbox|"
    "cxbox-all-opts|cxbox|--with-firewall --with-credentials --with-gcloud --with-gitconfig"
    "cxbox-args|cxbox|-- --version"
    "ompbox-default|ompbox|"
    "ompbox-all-opts|ompbox|--with-firewall --with-credentials --with-gcloud --with-gitconfig"
    "ompbox-args|ompbox|-- --version"
    # ompbox account profiles (fixtures under ~/.omp/profiles/ above)
    "ompbox-profile|ompbox|--profile red"
    "ompbox-profile-env|ompbox|--profile=redfree --with-credentials"
    "!ompbox-profile-missing|ompbox|--profile nope"
    "!ompbox-profile-invalid|ompbox|--profile ../evil"
    # apptainer runtime (the pod-as-host case): no clipboard/npm-global, SIF image
    "apptainer-ccbox-default|ccbox|--runtime apptainer"
    "apptainer-ccbox-all-opts|ccbox|--runtime apptainer --with-credentials --with-gcloud --with-gitconfig --with-teams --with-tmux"
    "apptainer-ccbox-shell|ccbox|--runtime=apptainer --shell"
    "apptainer-ocbox-default|ocbox|--runtime apptainer --with-credentials"
    "apptainer-qcbox-default|qcbox|--runtime apptainer"
    "apptainer-cxbox-args|cxbox|--runtime apptainer -- --version"
    "apptainer-ompbox-args|ompbox|--runtime apptainer -- --version"
    # runtime chosen by CODEBOX_RUNTIME, per-session scratch bound at /tmp
    "apptainer-env-var|ccbox|"
    "!apptainer-firewall|ccbox|--runtime apptainer --with-firewall"
    "!apptainer-build|ccbox|--runtime apptainer --build"
    "!unknown-runtime|ccbox|--runtime docker"
    # shared memory budget (podman): defaults are covered by every podman
    # scenario above; these set the CODEBOX_MEMORY_* variables (see below)
    "memory-absolute-live|ccbox|"
    "memory-percent|ompbox|"
    "memory-session|ccbox|"
    "memory-session-off|ocbox|"
    "memory-env-off|cxbox|"
    "memory-flag-off|ccbox|--no-memory-limit"
    "memory-unavailable|qcbox|"
    # clipboard: the Wayland socket is wired (found without $WAYLAND_DISPLAY),
    # except when SELinux is enforcing, where a container cannot connect to
    # it: the image bridge (shared dir + wl-paste shim) is mounted instead
    "clipboard-wayland|ccbox|"
    "clipboard-selinux|ccbox|"
    "!memory-invalid-max|ccbox|"
    "!memory-invalid-swap|ccbox|"
    "!memory-invalid-session|ccbox|"
    "!memory-invalid-slice|ccbox|"
)

# GitHub Apps on the host, and a confirmed repository for the workspace
APPS="${FAKE_HOME}/.config/codebox/github-apps"
for app in ccbox reviewer loose appid Acme/demo.js/ocbox; do
    mkdir -p "${APPS}/${app}"
    echo Iv23stub > "${APPS}/${app}/client-id"
    (umask 077; echo key > "${APPS}/${app}/private-key.pem")
done
echo 123456 > "${APPS}/appid/client-id"
chmod 644 "${APPS}/loose/private-key.pem"
CONFIRMED="${FAKE_HOME}/.config/codebox/github-repos/demo_$(echo -n "$(cd -P "$WORKSPACE" && pwd)" | md5sum | cut -c1-8)"
mkdir -p "$(dirname "$CONFIRMED")"
git init -q "$WORKSPACE"
printf '[user]\n\tname = Jane Doe\n\temail = jane@example.com\n' > "${ROOT}/gitconfig"

# Fixed environment for every run. Provider keys exercise env passthrough.
run_launcher() {  # uses the caller's name (scenario) and EXTRA_ENV
    local box="$1"; shift
    local -a stub_keys=(
        ANTHROPIC_API_KEY=anthropic-stub  # notsecret
        OPENAI_API_KEY=openai-stub  # notsecret
    )
    (
        cd "$WORKSPACE"
        env -i \
            PATH="${STUBS}:/usr/bin:/bin" \
            HOME="$FAKE_HOME" \
            TERM=xterm-256color \
            LANG=C.UTF-8 \
            TZ=UTC \
            NPM_PREFIX="$NPM_PREFIX" \
            RENDER_OUT="${OUT}/${name}.argv" \
            "${stub_keys[@]}" \
            AWS_REGION=eu-west-1 \
            NO_COLOR=1 \
            CODEBOX_CGROUP_ROOT="$CGROUP_ROOT" \
            CODEBOX_MEMINFO="$MEMINFO" \
            SYSTEMCTL_LOG="${OUT}/${name}.systemctl" \
            "${EXTRA_ENV[@]}" \
            "${BIN}/${box}" "$@" > "${OUT}/${name}.log" 2>&1 < /dev/null
    )
}

# Sort flag/value pairs, keep the image + command tail in order
normalize() {
    local -a tokens=() pairs=() tail=()
    mapfile -t tokens
    local i=0 n=${#tokens[@]}
    while (( i < n )); do
        local t="${tokens[$i]}"
        if [[ "$t" == -* ]]; then
            case "$t" in
                --rm|--init|-it|-i|-t|*=*) pairs+=("$t"); i=$((i+1)) ;;
                --userns|--no-home|--pid|--ipc|--cleanenv|--writable-tmpfs) pairs+=("$t"); i=$((i+1)) ;;
                *) pairs+=("$t ${tokens[$((i+1))]}"); i=$((i+2)) ;;
            esac
        else
            tail=("${tokens[@]:$i}")
            break
        fi
    done
    printf '%s\n' "${pairs[@]}" | LC_ALL=C sort
    echo "--"
    printf '%s\n' "${tail[@]}"
}

scrub() {
    sed -e "s#${ROOT}#ROOT#g" \
        -e 's#demo_[0-9a-f]\{8\}#demo_HASH#g' \
        -e 's#^\(quay.io/guimou/[a-z]*\|[a-z]*box\):[^ ]*$#\1:TAG#' \
        -e 's#/sifs/\([a-z]*box\)-[^ /]*\.sif$#/sifs/\1-TAG.sif#' \
        -e 's/\(demo\)-[0-9a-f]\{8\}-[0-9a-f]\{8\}\(.*\)$/\1-HASH-SESSION\2/'
}

status=0
mkdir -p "$GOLDEN_DIR"
for entry in "${SCENARIOS[@]}"; do
    IFS='|' read -r name box args <<< "$entry"
    args="${args//ROOT/$ROOT}"
    EXTRA_ENV=(NOOP=1)
    if [[ "$name" == apptainer-env-var ]]; then
        EXTRA_ENV=(CODEBOX_RUNTIME=apptainer "CODEBOX_SCRATCH_DIR=${ROOT}/scratch")
    elif [[ "$name" == ccbox-settings-env ]]; then
        EXTRA_ENV=(CCBOX_SETTINGS=redhat)
    fi
    case "${name#!}" in
        memory-absolute-live) EXTRA_ENV=(CODEBOX_MEMORY_MAX=48G CODEBOX_MEMORY_SWAP_MAX=0 STUB_SLICE_ACTIVE=0) ;;
        memory-percent)       EXTRA_ENV=(CODEBOX_MEMORY_MAX=60% CODEBOX_MEMORY_HIGH=50% CODEBOX_SLICE=agents.slice) ;;
        memory-session)       EXTRA_ENV=(CODEBOX_MEMORY_MAX=48G CODEBOX_MEMORY_SESSION_MAX=12G) ;;
        memory-session-off)   EXTRA_ENV=(CODEBOX_MEMORY_SESSION_MAX=infinity) ;;
        memory-env-off)       EXTRA_ENV=(CODEBOX_MEMORY_MAX=off) ;;
        memory-unavailable)   EXTRA_ENV=(STUB_CGROUP_MANAGER=cgroupfs) ;;
        clipboard-wayland)    EXTRA_ENV=("XDG_RUNTIME_DIR=${RUNTIME_DIR}" "CODEBOX_SELINUX_ROOT=${ROOT}/selinux-permissive") ;;
        clipboard-selinux)    EXTRA_ENV=("XDG_RUNTIME_DIR=${RUNTIME_DIR}" WAYLAND_DISPLAY=wayland-0 "CODEBOX_SELINUX_ROOT=${ROOT}/selinux-enforcing") ;;
        memory-invalid-max)   EXTRA_ENV=(CODEBOX_MEMORY_MAX=lots) ;;
        memory-invalid-swap)  EXTRA_ENV=(CODEBOX_MEMORY_SWAP_MAX=50%) ;;
        memory-invalid-session) EXTRA_ENV=(CODEBOX_MEMORY_SESSION_MAX=half) ;;
        memory-invalid-slice) EXTRA_ENV=(CODEBOX_SLICE=../evil) ;;
    esac
    origin=git@github.com:Acme/demo.js.git
    echo acme/demo.js > "$CONFIRMED"
    case "${name#!}" in
        github-app-no-identity)   EXTRA_ENV=("GIT_CONFIG_GLOBAL=/dev/null") ;;
        *github-app*)             EXTRA_ENV=("GIT_CONFIG_GLOBAL=${ROOT}/gitconfig") ;;
    esac
    case "${name#!}" in
        github-app-not-confirmed) rm -f "$CONFIRMED" ;;
        github-app-repo-changed)  origin=https://github.com/Acme/secret.git ;;
        github-app-not-installed) origin=https://github.com/Acme/other; echo Acme/other > "$CONFIRMED" ;;
        github-app-not-github)    origin=https://github.com.evil.example/Acme/demo.js.git ;;
    esac
    git -C "$WORKSPACE" config remote.origin.url "$origin"
    # Every scenario has a project PAT on disk (it must only be used on
    # request), except the ones testing a bad file
    rm -rf "${WORKSPACE}/.codebox" "${ROOT}/other-project"
    mkdir -p "${WORKSPACE}/.codebox" "${ROOT}/other-project"
    echo '*' > "${WORKSPACE}/.codebox/.gitignore"
    echo github_pat_other > "${ROOT}/other-project/github-token"  # notsecret
    case "${name#!}" in
        project-pat-missing)     ;;
        project-pat-no-gitignore) rm "${WORKSPACE}/.codebox/.gitignore"; echo github_pat_stub > "${WORKSPACE}/.codebox/github-token" ;;  # notsecret
        project-pat-invalid)     echo "not a token" > "${WORKSPACE}/.codebox/github-token" ;;
        project-pat-symlink)     ln -s "${ROOT}/other-project/github-token" "${WORKSPACE}/.codebox/github-token" ;;
        project-pat-symlink-dir) rm -rf "${WORKSPACE}/.codebox"; ln -s "${ROOT}/other-project" "${WORKSPACE}/.codebox" ;;
        *)                       echo github_pat_stub > "${WORKSPACE}/.codebox/github-token" ;;  # notsecret
    esac
    rm -rf "$SLICE_DIR"
    if [[ "$name" == !* ]]; then
        # Expected to be refused before anything is launched
        name="${name#!}"
        # shellcheck disable=SC2086
        if run_launcher "$box" $args; then
            echo "FAIL ${name}: expected the launcher to refuse this"
            status=1
        elif [[ -e "${OUT}/${name}.argv" ]]; then
            echo "FAIL ${name}: launcher failed but still launched a container"
            status=1
        elif ! grep -q 'ERROR' "${OUT}/${name}.log"; then
            echo "FAIL ${name}: refused without saying why"
            status=1
        else
            echo "ok   ${name} (refused)"
        fi
        continue
    fi
    # shellcheck disable=SC2086  # args are intentionally word-split
    run_launcher "$box" $args || {
        echo "FAIL ${name}: launcher exited with an error"
        cat "${OUT}/${name}.log"
        status=1
        continue
    }
    scrub < "${OUT}/${name}.argv" | normalize > "${OUT}/${name}.txt"
    for unit in "$SLICE_DIR"/*.slice; do
        [[ -f "$unit" ]] || continue
        { echo "## ${unit#"${FAKE_HOME}/"}"; cat "$unit"; } >> "${OUT}/${name}.txt"
    done
    if [[ -f "${OUT}/${name}.systemctl" ]]; then
        { echo "## systemctl calls"; cat "${OUT}/${name}.systemctl"; } >> "${OUT}/${name}.txt"
    fi
    if [[ "$MODE" == record ]]; then
        cp "${OUT}/${name}.txt" "${GOLDEN_DIR}/${name}.txt"
        echo "recorded ${name}"
    elif diff -u "${GOLDEN_DIR}/${name}.txt" "${OUT}/${name}.txt"; then
        echo "ok   ${name}"
    else
        echo "FAIL ${name}"
        status=1
    fi
done
exit $status
