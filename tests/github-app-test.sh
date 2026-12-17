#!/bin/bash
# Functional test of the GitHub App support (lib/box-common.sh): runs the real
# setup and host helper against a stub `curl`, with a generated key, then uses
# the container side (credential helper, gh wrapper, commit hook) from here.
# Needs openssl and Git 2.54 or later (config-based hooks); no network.

set -euo pipefail

TESTS_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/codebox-app.XXXXXX")"
SESSION=""
trap '[[ -z "$SESSION" ]] || kill "$SESSION" 2> /dev/null || true; rm -rf "$ROOT"' EXIT

export HOME="${ROOT}/home" STATE="${ROOT}/state" XDG_RUNTIME_DIR="${ROOT}/run"
mkdir -p "$HOME" "$STATE" "$XDG_RUNTIME_DIR" "${ROOT}/stubs" "${ROOT}/repo"
APP="${HOME}/.config/codebox/github-apps/ccbox"
mkdir -p "$APP"
echo Iv23test > "${APP}/client-id"
(umask 077; openssl genrsa -out "${APP}/private-key.pem" 2048 2> /dev/null)
openssl rsa -in "${APP}/private-key.pem" -pubout -out "${ROOT}/public.pem" 2> /dev/null

# Records arguments and bearers; each token request gives a new token, unless
# the file "down" exists
cat > "${ROOT}/stubs/curl" <<'EOF'
#!/bin/bash
echo "$*" >> "${STATE}/args"
bearer="$(sed 's/^Authorization: Bearer //')"
case "${*: -1}" in
    */access_tokens)
        [[ -e "${STATE}/down" ]] && { echo failed >> "${STATE}/failures"; exit 7; }
        echo "$bearer" > "${STATE}/jwt"
        echo x >> "${STATE}/count"
        printf '{\n  "token": "ghs_%s",\n  "expires_at": "x"\n}\n' "$(wc -l < "${STATE}/count")" ;;
    */installation/token) echo "$bearer" > "${STATE}/revoked" ;;
    */installation) printf '{\n  "id": 42,\n  "account": {\n    "id": 9\n  }\n}\n' ;;
    */app)          printf '{\n  "id": 1,\n  "client_id": "Iv23test",\n  "slug": "demo-bot"\n}\n' ;;
    */users/*)      printf '{"login":"demo-bot[bot]","id":77}' ;;
    *)              exit 22 ;;
esac
EOF
chmod +x "${ROOT}/stubs/curl"
export PATH="${ROOT}/stubs:${PATH}"

git config --global user.name "Jane Doe"
git config --global user.email jane@example.com
git init -q -b main "${ROOT}/repo"
git -C "${ROOT}/repo" config user.email evil@example.com
git -C "${ROOT}/repo" config remote.origin.url git@github.com:Acme/demo.git

status=0
check() {  # description, expected, actual
    if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; status=1; fi
}
wait_for() {  # up to 10 s for the command to succeed
    local i
    for (( i = 0; i < 100; i++ )); do "$@" && return 0; sleep 0.1; done
    return 1
}

# The session: a separate process, as the helper lives as long as it does
cat > "${ROOT}/session.sh" <<'EOF'
#!/bin/bash
BOX_NAME="ccbox" REGISTRY_IMAGE="guimou/ccbox" SCRIPT_DIR="$1/.."
source "$1/../lib/box-common.sh"
set +e
WORKSPACE_DIR="$2" PROJECT_KEY=demo_1 CONTAINER_NAME=app-test GITHUB_APP_NAME=""
mkdir -p "${HOME}/.config/codebox/github-repos"
echo Acme/demo > "${HOME}/.config/codebox/github-repos/demo_1"
setup_github_app || exit 1
printf '%s\n' "${BOX_SPEC[@]}" > "${STATE}/spec.new"
echo "$GITHUB_APP_STATUS" > "${STATE}/status"
mv "${STATE}/spec.new" "${STATE}/spec"
exec sleep 60
EOF
CODEBOX_GITHUB_RENEW=2 bash "${ROOT}/session.sh" "$TESTS_DIR" "${ROOT}/repo" &
SESSION=$!
wait_for test -f "${STATE}/spec" || { echo "FAIL setup"; exit 1; }

BASE="${XDG_RUNTIME_DIR}/codebox-github/app-test"
SHARED="${BASE}/shared"
check "reports the bot and the repository" "demo-bot[bot] on Acme/demo (App from $(cd -P "$APP" && pwd))" "$(cat "${STATE}/status")"
check "passes no token in the environment" "" "$(grep -E '^env\|(GH|GITHUB)_TOKEN' "${STATE}/spec" || true)"

IFS=. read -r header payload signature < "${STATE}/jwt"
unb64() { local v; v="$(tr '_-' '/+' <<< "$1")"; while (( ${#v} % 4 )); do v+="="; done; base64 -d <<< "$v"; }
unb64 "$signature" > "${ROOT}/signature"
check "signs the JWT with the App's key" "Verified OK" \
    "$(printf '%s' "${header}.${payload}" | openssl dgst -sha256 -verify "${ROOT}/public.pem" -signature "${ROOT}/signature")"
check "identifies the App by its client ID" "Iv23test" "$(unb64 "$payload" | sed 's/.*"iss":"\([^"]*\)".*/\1/')"
check "limits the token to the repository" "yes" "$(grep -q '{"repositories":\["demo"\]}' "${STATE}/args" && echo yes)"

# --- Container side: same settings, with the mount point replaced
for script in gh commit-hook; do
    sed "s#/run/codebox-github#${SHARED}#g; s#/usr/bin/gh#${ROOT}/real-gh#" "${SHARED}/${script}" > "${ROOT}/${script}"
    chmod +x "${ROOT}/${script}"
done
# shellcheck disable=SC2016  # expanded by the stub
printf '#!/bin/sh\necho "$GH_TOKEN ${GITHUB_TOKEN:-unset} $*"\n' > "${ROOT}/real-gh"
chmod +x "${ROOT}/real-gh"
while IFS='|' read -r kind name value; do
    [[ "$kind" == env ]] || continue
    value="${value//\/run\/codebox-github\/commit-hook/${ROOT}/commit-hook}"
    export "${name}=${value//\/run\/codebox-github/${SHARED}}"
done < "${STATE}/spec"
cd "${ROOT}/repo"

credential() { printf 'protocol=https\nhost=%s\n\n' "$1" | GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=true git credential fill 2> /dev/null | grep '^password=' || true; }
same_token() { [[ "$(credential github.com)" == "password=$(cat "${SHARED}/token")" ]]; }
check "git gets the current token" "yes" "$( (same_token || same_token) && echo yes)"
check "git offers it to no other host" "" "$(credential example.com | grep ghs_ || true)"
check "gh gets the token" "yes unset pr list" "$(GITHUB_TOKEN=old "${ROOT}/gh" pr list | sed 's/^ghs_[0-9]*/yes/')"
check "SSH remotes go through HTTPS" "https://github.com/Acme/demo.git" "$(git remote get-url origin)"

git remote set-url origin https://github.com/Acme/demo.git
git config --global url.git@github.com:.insteadOf https://github.com/
git config --global url.git@github.com:.pushInsteadOf https://github.com/
check "even when the user's gitconfig forces SSH" "https://github.com/Acme/demo.git https://github.com/Acme/demo.git" \
    "$(git remote get-url origin) $(git remote get-url --push origin)"

trailer="Co-authored-by: Jane Doe <jane@example.com>"
last() { git log -1 --format="$1"; }
git commit -q --allow-empty -m one
check "the bot is the author" "demo-bot[bot] <77+demo-bot[bot]@users.noreply.github.com>" "$(last '%an <%ae>')"
check "the user is co-author" "$trailer" "$(last %b)"
git commit -q --amend --allow-empty --no-edit
check "amending adds no duplicate" "$trailer" "$(last %b)"
GIT_EDITOR="sed -i 1s/^/typed/" git commit -q --allow-empty
check "also for a message typed in an editor" "typed ${trailer}" "$(last '%s %b')"
before="$(git rev-parse HEAD)"
GIT_EDITOR=true git commit -q --allow-empty > /dev/null 2>&1 || true
check "an empty message still aborts the commit" "$before" "$(git rev-parse HEAD)"
git commit -q --no-verify --allow-empty -m four
check "--no-verify does not skip the co-author" "$trailer" "$(last %b)"
git switch -q -c side
echo a > a; git add a; git commit -q --author='Al <al@example.com>' -m two
check "someone else's commit is left alone" "" "$(last %b)"
git switch -q main
echo b > b; git add b; git commit -q -m three
git cherry-pick side > /dev/null
check "also when cherry-picked" "" "$(last %b)"
git merge -q --no-edit side
check "merge commits have the co-author" "$trailer" "$(last %b)"

# --- Which App directory is used, for the repositories of several owners
APPS="$(cd -P "${HOME}/.config/codebox/github-apps" && pwd)"
for app in Acme/coder Acme/reviewer Acme/special/ccbox Other/ccbox/ccbox; do
    mkdir -p "${APPS}/${app}"
    cp -p "${APP}/client-id" "${APP}/private-key.pem" "${APPS}/${app}/"
done
ln -s coder "${APPS}/Acme/ccbox"
mkdir -p "${APPS}/Broken/ccbox"
echo Iv23test > "${APPS}/Broken/ccbox/client-id"
cat > "${ROOT}/app-for.sh" <<'EOF'
#!/bin/bash
BOX_NAME="ccbox" REGISTRY_IMAGE="guimou/ccbox" SCRIPT_DIR="$1/.."
source "$1/../lib/box-common.sh"
GITHUB_APP_NAME="$3"
dir="$(github_app_dir "$2" 2> /dev/null)" || { echo refused; exit; }
echo "${dir#*/github-apps/}"
EOF
app_for() { bash "${ROOT}/app-for.sh" "$TESTS_DIR" "$1" "$2"; }  # owner/repo, App name
check "uses the owner's App, through a symlink" "Acme/coder" "$(app_for Acme/demo "")"
check "selects the owner's App by name" "Acme/reviewer" "$(app_for Acme/demo reviewer)"
check "prefers the repository's App" "Acme/special/ccbox" "$(app_for Acme/special "")"
check "falls back to the general App" "ccbox" "$(app_for Nobody/demo "")"
check "never uses another owner's App" "refused" "$(app_for Other/demo reviewer)"
check "a repository named like the launcher keeps its App" "Other/ccbox/ccbox" "$(app_for Other/ccbox "")"
check "and its directory is not taken for the owner's App" "ccbox" "$(app_for Other/demo "")"
check "an incomplete owner's App is refused, not skipped" "refused" "$(app_for Broken/demo "")"

# --- Renewal and end of session
# shellcheck disable=SC2317,SC2329  # called through wait_for
renewed() { [[ "$(cat "${SHARED}/token")" != "$1" ]]; }
check "renews the token" "yes" "$(wait_for renewed "$(cat "${SHARED}/token")" && echo yes)"
touch "${STATE}/down"
sleep 0.5; before="$(cat "${SHARED}/token")"
wait_for test -f "${STATE}/failures" || true
check "keeps the token when a renewal fails" "$before" "$(cat "${SHARED}/token")"
rm "${STATE}/down"
check "recovers afterwards" "yes" "$(wait_for renewed "$before" && echo yes)"

kill "$SESSION"; wait "$SESSION" 2> /dev/null || true; SESSION=""
# shellcheck disable=SC2317,SC2329  # called through wait_for
gone() { [[ ! -e "$BASE" ]]; }
check "removes the session directory at the end" "yes" "$(wait_for gone && echo yes)"
check "revokes the last token" "ghs_$(wc -l < "${STATE}/count" | tr -d ' ')" "$(cat "${STATE}/revoked" 2> /dev/null)"
check "never shows a token or JWT in arguments" "" "$(grep -E 'ghs_|Bearer|eyJ' "${STATE}/args" || true)"
exit $status
