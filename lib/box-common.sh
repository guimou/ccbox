#!/bin/bash
# Shared launcher engine for the harness containers (ccbox / ocbox / qcbox / cxbox / ompbox).
#
# This file is sourced by the thin per-harness wrappers, which must define
# the following variables before sourcing:
#   BOX_NAME        - launcher/image name (ccbox, ocbox, qcbox, cxbox, ompbox)
#   HARNESS_TITLE   - human-readable harness name (e.g. "Claude Code")
#   HARNESS_CLI     - CLI binary to run inside the container
#   REGISTRY_IMAGE  - registry repository (e.g. "guimou/ccbox")
#   VERSION_FLAG    - CLI flag to select the harness version (e.g. "--claude-version")
#   VERSION_FILE    - version pin file in the repo (e.g. "CLAUDE_VERSION")
#   ENV_PASSTHROUGH_REGEX - grep -E regex of env var prefixes to forward
#   ENV_PASSTHROUGH_VARS  - array of specific env var names to forward
#   ENV_PASSTHROUGH_EXCLUDE_REGEX - optional grep -E regex of env var names to
#                             never forward, even if ENV_PASSTHROUGH_REGEX
#                             matches them (e.g. a var that must always come
#                             from the mounted layout, not the host). Defaults
#                             to empty (nothing excluded) when a wrapper does
#                             not set it.
#
# And the following hook functions (all optional, defaults are no-ops):
#   harness_parse_arg "$@"  - consume harness-specific CLI args; set ARG_SHIFT
#                             to the number of consumed args and return 0,
#                             or return 1 if the arg is not recognized
#   harness_extra_help      - print harness-specific options for --help
#   harness_ensure_config   - create host-side global config files/dirs
#   harness_setup_project   - create host-side per-project dirs (PROJECT_KEY
#                             and WORKSPACE_DIR are set when this is called)
#   harness_mounts          - declare harness mounts/env with add_mount,
#                             add_optional_mount and add_env
#   harness_pre_run         - last-minute adjustments before launch; may call
#                             add_env, edit EXTRA_ARGS, and set LAUNCH_CMD
#                             (shell command string) plus NEEDS_SHELL=true to
#                             run via bash -c
#   harness_log_status      - print extra harness-specific status lines
#
# The wrapper must call box_main "$@" after sourcing this file.
#
# Runtime backends
# ----------------
# The engine collects what a session needs in a runtime-neutral form: an
# ordered list of bind mounts and environment variables (BOX_SPEC, filled by
# add_mount / add_env), the image tag, and the command to run. A runtime
# backend turns that into the actual command line. Two backends exist:
#   podman     - rootless Podman on a workstation (the default when present)
#   apptainer  - Apptainer running a SIF converted from the same OCI image,
#                for a long-lived pod on Kubernetes/OpenShift where the pod
#                plays the role of the host (see docs/kubernetes.md)
# Selection: --runtime NAME, else $CODEBOX_RUNTIME, else podman if installed,
# else apptainer if installed. The backend interface:
#   rt_check          - the runtime is usable on this host (exit otherwise)
#   rt_list_sessions  - implement --list-sessions
#   rt_build_image    - implement --build / --build-base
#   rt_resolve_image  - set IMAGE_REF for the requested tag (pull if needed)
#   rt_render         - build RUN_ARGS (argv after the runtime binary)
#                       from BOX_SPEC, the launch command and the flags
#   rt_exec           - exec the runtime with RUN_ARGS
# plus two capability flags set by select_runtime: RT_HOST_FEATURES (the
# host has a desktop: clipboard, audio, npm-global are wired) and
# RT_FIREWALL (the in-container firewall can be used).

set -e

# Detect OS
detect_os() {
    case "$(uname -s)" in
        Linux*)     echo "linux";;
        Darwin*)    echo "macos";;
        *)          echo "unknown";;
    esac
}

OS_TYPE=$(detect_os)

# --- Runtime-neutral session spec ------------------------------------------

# Ordered list of "mount|HOST|CONTAINER|OPTS" and "env|NAME|VALUE" entries.
# Order is preserved so that later entries override earlier ones the way the
# runtime would apply them (a file mounted over a directory mount, an env var
# set twice).
BOX_SPEC=()

# Bind-mount $1 (host path) at $2 (container path). $3 is a comma-separated
# list of options, empty (or omitted) for a plain read-write mount:
#   ro       read-only
#   nolabel  shared system path (socket, /etc file): the backend must not
#            SELinux-relabel it, since that would affect the host
add_mount() {
    BOX_SPEC+=("mount|$1|$2|${3:-}")
}

# Set environment variable $1 to $2 inside the container.
add_env() {
    BOX_SPEC+=("env|$1|$2")
}

# Status lines for opt-in mounts added via add_optional_mount, printed by
# box_main after harness_log_status.
OPTIONAL_MOUNT_STATUS=()

# Opt-in mount helper: if the flag named by $1 is set, mount $2 (host path)
# at $3 (container path) with $4 as mount opts (e.g. "ro"). If the host path
# is missing, warn and reset the flag to false (the summary then reports the
# mount as not mounted). A host path ending in "/" is expected to be a
# directory, any other path a file.
# Pass "force_mount" as $5 for paths that are guaranteed to exist (created
# earlier, e.g. by harness_ensure_config). When the flag was set, records a
# status line in OPTIONAL_MOUNT_STATUS for the launch summary:
# "<label>: mounted" plus an optional suffix ($7, e.g. " (shared across
# projects)"), or "<label>: not mounted (use --with-<opt>)", where <label>
# is $6 and <opt> defaults to the flag name with a leading "WITH_" stripped
# and lowercased (so WITH_GCLOUD -> "gcloud", matching --with-gcloud).
# Pass "no_status" as $8 to record no status line (the caller prints its own
# summary line, e.g. from harness_log_status).
add_optional_mount() {
    local flag_var="$1" host_path="$2" container_path="$3" opts="${4:-}" force_mount="${5:-}"
    local no_status="${8:-}"
    local flag_opt="${flag_var#WITH_}"
    flag_opt="${flag_opt,,}"
    local status_label="${6:-$flag_opt}" mounted_suffix="${7:-}"
    if ! declare -p "$flag_var" >/dev/null 2>&1; then
        log_error "add_optional_mount: unknown flag variable '$flag_var'"
        return 1
    fi
    # Read the flag's current value; a falsy flag means the opt-in mount
    # was not requested, so there is nothing to do.
    local flag_value=${!flag_var:-}
    [[ "$flag_value" == true ]] || return 0

    # A trailing "/" only marks the expected type; the mount and warning use
    # the stripped path.
    local path="${host_path%/}" exists=false
    if [[ "$force_mount" == force_mount ]]; then
        exists=true
    elif [[ "$host_path" == */ && -d "$host_path" ]]; then
        exists=true
    elif [[ -f "$path" ]]; then
        exists=true
    fi

    if $exists; then
        add_mount "$path" "$container_path" "$opts"
        if [[ "$no_status" != no_status ]]; then
            OPTIONAL_MOUNT_STATUS+=("${status_label}: mounted${mounted_suffix}")
        fi
    else
        log_warn "$path not found on host, --with-${flag_opt} ignored"
        eval "$flag_var=false"
        if [[ "$no_status" != no_status ]]; then
            OPTIONAL_MOUNT_STATUS+=("${status_label}: not mounted (use --with-${flag_opt})")
        fi
    fi
}

# Registry configuration
REGISTRY="quay.io"
FULL_REGISTRY_IMAGE="${REGISTRY}/${REGISTRY_IMAGE}"
LOCAL_IMAGE_NAME="${BOX_NAME}"
# Harness-independent base image (Dockerfile.base). Local builds start FROM a
# locally built codebox-base when one exists (or --build-base was given),
# otherwise from the published one.
LOCAL_BASE_IMAGE="codebox-base:latest"
REGISTRY_BASE_IMAGE="quay.io/guimou/codebox-base:latest"

# Generate a unique session identifier
generate_session_id() {
    if [[ -f /proc/sys/kernel/random/uuid ]]; then
        cut -c1-8 < /proc/sys/kernel/random/uuid
    else
        # macOS fallback
        uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-8
    fi
}

# Compute the project key ({name}_{hash}) for a workspace directory.
# Used to key per-project host-side state directories.
project_key() {
    local workspace_dir="$1"
    local project_name
    project_name=$(basename "$workspace_dir")
    # Sanitize: lowercase, replace invalid chars with dashes
    project_name=$(echo "$project_name" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9-]/-/g')
    local path_hash
    if command -v md5sum &> /dev/null; then
        path_hash=$(echo -n "$workspace_dir" | md5sum | cut -c1-8)
    else
        # macOS fallback
        path_hash=$(echo -n "$workspace_dir" | md5 | cut -c1-8)
    fi
    echo "${project_name}_${path_hash}"
}

# Generate a unique container name based on workspace directory
# If session_id is provided, appends it for multi-session support
generate_container_name() {
    local workspace_dir="$1"
    local session_id="$2"
    local key
    key=$(project_key "$workspace_dir")
    # Container names use dashes rather than underscores
    key="${key/_/-}"

    if [[ -n "$session_id" ]]; then
        echo "${BOX_NAME}-${key}-${session_id}"
    else
        echo "${BOX_NAME}-${key}"
    fi
}

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

# Warnings and errors go to stderr: some functions return a value on stdout
log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1" >&2
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1" >&2
}

# Default no-op implementations of the harness hooks
if ! declare -F harness_parse_arg >/dev/null;    then harness_parse_arg() { return 1; }; fi
if ! declare -F harness_extra_help >/dev/null;   then harness_extra_help() { :; }; fi
if ! declare -F harness_ensure_config >/dev/null; then harness_ensure_config() { :; }; fi
if ! declare -F harness_setup_project >/dev/null; then harness_setup_project() { :; }; fi
if ! declare -F harness_mounts >/dev/null;       then harness_mounts() { :; }; fi
if ! declare -F harness_pre_run >/dev/null;      then harness_pre_run() { :; }; fi
if ! declare -F harness_log_status >/dev/null;   then harness_log_status() { :; }; fi

# Show installation instructions for the current OS and shell
show_install_instructions() {
    local install_dir="${HOME}/.local/bin"
    local script_path="${WRAPPER_PATH}"
    local engine_path="${SCRIPT_DIR}/lib/box-common.sh"
    [[ -f "$engine_path" ]] || engine_path="${SCRIPT_DIR}/box-common.sh"

    echo "Installation Instructions"
    echo "========================="
    echo ""
    echo "1. Create the bin directory (if needed):"
    echo "   mkdir -p ${install_dir}"
    echo ""
    echo "2. Install the launcher and the shared engine. Either symlink from"
    echo "   this clone (picks up updates and version pin files automatically):"
    echo "   ln -sf ${script_path} ${install_dir}/${BOX_NAME}"
    echo ""
    echo "   Or copy the two files directly (no clone needed):"
    echo "   cp ${script_path} ${install_dir}/${BOX_NAME}"
    echo "   cp ${engine_path} ${install_dir}/box-common.sh"
    echo ""
    echo "3. Add to your PATH (if not already):"

    local shell_name
    shell_name=$(basename "$SHELL")
    case "$shell_name" in
        zsh)
            echo "   echo 'export PATH=\"\${HOME}/.local/bin:\${PATH}\"' >> ~/.zshrc"
            echo "   source ~/.zshrc"
            ;;
        bash)
            if [[ "$OS_TYPE" == "macos" ]]; then
                echo "   echo 'export PATH=\"\${HOME}/.local/bin:\${PATH}\"' >> ~/.bash_profile"
                echo "   source ~/.bash_profile"
            else
                echo "   echo 'export PATH=\"\${HOME}/.local/bin:\${PATH}\"' >> ~/.bashrc"
                echo "   source ~/.bashrc"
            fi
            ;;
        *)
            echo "   Add ${install_dir} to your shell's PATH"
            ;;
    esac

    echo ""
    echo "4. Verify installation:"
    echo "   ${BOX_NAME} --help"

    if [[ "$OS_TYPE" == "macos" ]]; then
        echo ""
        echo "macOS Notes:"
        echo "  - Install Podman Desktop: https://podman-desktop.io/downloads"
        echo "  - Or via Homebrew: brew install podman"
        echo "  - Start the Podman machine: podman machine start"
        echo "  - For Apple Silicon, build a local ARM64 image: ${BOX_NAME} --build"
    fi
}

show_help() {
    echo "Usage: ${BOX_NAME} [OPTIONS] [-- ${HARNESS_CLI^^}_ARGS...]"
    echo ""
    echo "Run ${HARNESS_TITLE} in a container. By default, pulls from ${FULL_REGISTRY_IMAGE}."
    echo ""
    echo "Options:"
    echo "  --build                  Build image locally (harness layer on top of the base image)"
    echo "  --build-base             Also build the base image locally from Dockerfile.base (implies --build)"
    echo "  --local                  Use locally-built image instead of pulling"
    printf "  %-24s %s\n" "${VERSION_FLAG} VERSION" "Use specific ${HARNESS_TITLE} version"
    echo "  --with-firewall          Enable network firewall restrictions"
    echo "  --no-clipboard           Disable clipboard access (for extra security)"
    echo "  --npm-global PATH        Mount npm global prefix (auto-detected if not set)"
    echo "  --with-github-app[=NAME] Act on GitHub as your GitHub App's bot, on this repository only (default NAME: ${BOX_NAME})"
    echo "  --with-project-pat       Pass the GitHub PAT saved in ./.codebox/github-token"
    echo "  --with-personal-token    Pass your own GitHub token, from the host's gh CLI (access to all your repos)"
    echo "  --github-token TOKEN     Pass this GitHub token"
    echo "  --no-github              Pass no GitHub token (default; overrides the flags above)"
    echo "  --with-gcloud            Mount ~/.config/gcloud read-only (for Vertex AI)"
    echo "  --with-gitconfig         Mount ~/.gitconfig read-only (git identity and config)"
    echo "  --mount HOST:CONTAINER[:ro]  Bind-mount an extra host directory (repeatable)"
    echo "  --list-sessions          List active sessions for this project"
    echo "  --shell                  Start an interactive bash shell instead of ${HARNESS_CLI} (same mounts; for troubleshooting)"
    echo "  --install                Show installation instructions"
    echo "  --runtime NAME           Container runtime: podman (default when installed) or apptainer"
    echo "  --pull                   apptainer: re-pull the SIF even if one exists for this version"
    echo "  --no-memory-limit        Run this session outside the shared memory budget (podman)"
    harness_extra_help
    echo "  -h, --help               Show this help message"
    echo ""
    echo "Examples:"
    echo "  ${BOX_NAME}                              # Pull latest and run"
    echo "  ${BOX_NAME} ${VERSION_FLAG} 1.2.3        # Pull specific version"
    echo "  ${BOX_NAME} --local                      # Use local image"
    echo "  ${BOX_NAME} --build                      # Build locally"
    echo "  ${BOX_NAME} --build-base                 # Rebuild the base image too (Apple Silicon, base changes)"
    echo "  ${BOX_NAME} --with-firewall              # Run with network restrictions"
    echo "  ${BOX_NAME} --with-project-pat           # GitHub access with this project's PAT"
    echo "  ${BOX_NAME} -- --version                 # Pass args to ${HARNESS_CLI}"
    echo "  ${BOX_NAME} --shell                      # Open a shell in the container instead of ${HARNESS_CLI}"
    echo ""
    echo "Shared memory budget (podman on Linux; one budget for all ccbox/ocbox/qcbox/cxbox/ompbox sessions):"
    echo "  CODEBOX_MEMORY_MAX       Hard limit for all sessions together (default 80% of RAM; 'off' disables)"
    echo "  CODEBOX_MEMORY_HIGH      Throttling threshold (default 90% of the max)"
    echo "  CODEBOX_MEMORY_SWAP_MAX  Swap the sessions may use (default 2G)"
    echo "  CODEBOX_MEMORY_SESSION_MAX  Hard limit for one session (default half of the max; 'infinity' for none)"
}

# Read version from the harness version file if not specified via command line
read_version_file() {
    # shellcheck disable=SC2153  # VERSION_FILE is set by the harness wrapper
    local version_file="${SCRIPT_DIR}/${VERSION_FILE}"
    if [[ -f "$version_file" ]]; then
        local version
        version=$(tr -d '[:space:]' < "$version_file")
        if [[ -n "$version" && "$version" != "latest" ]]; then
            echo "$version"
        fi
    fi
}

# Determine image tag based on CLI arg, version file, or default to latest
determine_image_tag() {
    local tag="${HARNESS_VERSION}"
    if [[ -z "$tag" ]]; then
        tag=$(read_version_file)
    fi
    if [[ -z "$tag" ]]; then
        tag="latest"
    fi
    echo "$tag"
}

# --- Runtime backend: podman ------------------------------------------------
# Rootless Podman on a workstation (Linux or macOS with a Podman machine).

# Volume flag helper - adds :z for SELinux relabeling on Linux
# On macOS, Podman VM uses virtiofs which doesn't support SELinux labels
vol_flag() {
    local opts="$1"
    # shellcheck disable=SC2015
    [[ "$OS_TYPE" == "linux" ]] && local label="z" || local label=""

    if [[ -n "$opts" && -n "$label" ]]; then
        echo ":${opts},${label}"
    elif [[ -n "$label" ]]; then
        echo ":${label}"
    elif [[ -n "$opts" ]]; then
        echo ":${opts}"
    fi
}

podman_rt_check() {
    if ! command -v podman &> /dev/null; then
        log_error "podman is not installed or not in PATH"
        if [[ "$OS_TYPE" == "macos" ]]; then
            log_error "Install Podman Desktop from: https://podman-desktop.io/downloads"
            log_error "Or install via Homebrew: brew install podman"
        fi
        exit 1
    fi

    # On macOS, check if podman machine is running
    if [[ "$OS_TYPE" == "macos" ]]; then
        if ! podman machine list 2>/dev/null | grep -q "Currently running"; then
            log_warn "Podman machine might not be running"
            log_info "Start it with: podman machine start"
        fi
    fi
}

podman_rt_list_sessions() {
    local base_name
    base_name=$(generate_container_name "$WORKSPACE_DIR")
    podman ps --filter "name=^${base_name}" --format "table {{.Names}}\t{{.Status}}\t{{.CreatedAt}}"
}

# Pull image from registry
pull_image() {
    local image_ref="$1"
    log_info "Pulling image: $image_ref"
    if ! podman pull "$image_ref"; then
        log_error "Failed to pull image: $image_ref"
        log_error "To build locally instead: ${BOX_NAME} --build"
        return 1
    fi
}

# Build the base image locally (Dockerfile.base -> codebox-base:latest)
build_base_image() {
    if [[ ! -f "${SCRIPT_DIR}/Dockerfile.base" ]]; then
        log_error "No Dockerfile.base found in ${SCRIPT_DIR}"
        exit 1
    fi
    log_info "Building base image: ${LOCAL_BASE_IMAGE}"
    podman build -f "${SCRIPT_DIR}/Dockerfile.base" -t "$LOCAL_BASE_IMAGE" "$SCRIPT_DIR"
    log_info "Base image built successfully: ${LOCAL_BASE_IMAGE}"
}

# Pick the base image for a local harness build; sets BASE_IMAGE_REF
resolve_base_image() {
    if $BUILD_BASE; then
        build_base_image
        BASE_IMAGE_REF="$LOCAL_BASE_IMAGE"
        return
    fi
    if podman image exists "$LOCAL_BASE_IMAGE"; then
        log_info "Using local base image: ${LOCAL_BASE_IMAGE} (rebuild with --build-base)"
        BASE_IMAGE_REF="$LOCAL_BASE_IMAGE"
        return
    fi
    case "$(uname -m)" in
        arm64|aarch64)
            # The published base is x86_64 only; build a native one
            log_info "No local base image and the registry base is x86_64 only, building it natively"
            build_base_image
            BASE_IMAGE_REF="$LOCAL_BASE_IMAGE"
            ;;
        *)
            log_info "Using published base image: ${REGISTRY_BASE_IMAGE} (or --build-base to build it locally)"
            BASE_IMAGE_REF="$REGISTRY_BASE_IMAGE"
            ;;
    esac
}

# Build image locally
podman_rt_build_image() {
    if [[ ! -f "${SCRIPT_DIR}/Dockerfile" ]]; then
        log_error "No Dockerfile found in ${SCRIPT_DIR}"
        log_error "Building locally requires a clone of the repository:"
        log_error "  git clone https://github.com/guimou/ccbox.git"
        exit 1
    fi

    resolve_base_image
    local base_image="$BASE_IMAGE_REF"

    local tag
    tag=$(determine_image_tag)
    local full_tag="${LOCAL_IMAGE_NAME}:${tag}"

    log_info "Building container image: $full_tag (from ${base_image})"
    BUILD_ARGS=(--build-arg "BASE_IMAGE=${base_image}" --build-arg "HARNESS=${HARNESS}")

    if [[ "$tag" != "latest" ]]; then
        log_info "Using ${HARNESS_TITLE} version: $tag"
        BUILD_ARGS+=(--build-arg "HARNESS_VERSION=${tag}")
    else
        log_info "Using latest ${HARNESS_TITLE} version"
    fi

    podman build "${BUILD_ARGS[@]}" -f "${SCRIPT_DIR}/Dockerfile" -t "$full_tag" "$SCRIPT_DIR"

    # Also tag as latest for convenience
    if [[ "$tag" != "latest" ]]; then
        podman tag "$full_tag" "${LOCAL_IMAGE_NAME}:latest"
    fi

    log_info "Image built successfully: $full_tag"
}

# Set IMAGE_REF for IMAGE_TAG: a locally built image (--local, or an ARM64
# one found on macOS) or the registry image, pulled now.
podman_rt_resolve_image() {
    # On macOS, auto-detect and prefer local ARM64 image to avoid x86 emulation
    if [[ "$OS_TYPE" == "macos" ]] && ! $USE_LOCAL && podman image exists "${LOCAL_IMAGE_NAME}:${IMAGE_TAG}"; then
        log_info "Found local ARM64 image, using it to avoid emulation"
        USE_LOCAL=true
    fi

    if $USE_LOCAL; then
        # Local mode: use locally-built image
        IMAGE_REF="${LOCAL_IMAGE_NAME}:${IMAGE_TAG}"
        if ! podman image exists "$IMAGE_REF"; then
            log_error "Local image '$IMAGE_REF' not found"
            log_error "Build it with: ${BOX_NAME} --build"
            exit 1
        fi
        log_info "Using local image: $IMAGE_REF"
    else
        # Registry mode: pull from quay.io
        IMAGE_REF="${FULL_REGISTRY_IMAGE}:${IMAGE_TAG}"
        if ! pull_image "$IMAGE_REF"; then
            exit 1
        fi
    fi
}

# --- Shared memory budget (podman on Linux) ---------------------------------
# Every podman session of every launcher (ccbox, ocbox, qcbox, cxbox, ompbox)
# joins one systemd user slice, so all agents together share a single memory
# budget: when they reach it, the kernel throttles and then OOM-kills inside
# the slice, and the rest of the desktop keeps running. Each session also gets
# its own hard limit (podman --memory) below the slice's throttling threshold,
# so one runaway session is OOM-killed inside its own container before it can
# put the whole slice under pressure: on a host running systemd-oomd (Fedora's
# default), sustained pressure on the slice gets a whole container killed, and
# not necessarily the one using the memory. The slice unit and the session
# limit are generated from these variables (percentages are of physical RAM,
# so the defaults fit any machine; set absolute sizes per machine to override):
#   CODEBOX_MEMORY_MAX       hard limit of the slice (default 80%), or "off"
#                            to run sessions without a budget
#   CODEBOX_MEMORY_HIGH      throttling threshold (default 90% of the max)
#   CODEBOX_MEMORY_SWAP_MAX  swap the slice may use (default 2G)
#   CODEBOX_MEMORY_SESSION_MAX  hard limit of one session (default half of
#                            the slice's limit, or of CODEBOX_MEMORY_HIGH when
#                            that is set), or "infinity" for none
#   CODEBOX_SLICE            slice name (default codebox.slice)
# Sizes take systemd syntax: a number with an optional K/M/G/T suffix, a
# percentage, or "infinity". CODEBOX_CGROUP_ROOT (default /sys/fs/cgroup) and
# CODEBOX_MEMINFO (default /proc/meminfo) exist for the tests.

MEMORY_BUDGET_STATUS=""

# Validate a size value ($2) for the variable named $1; empty is allowed.
check_memory_size() {
    local name="$1" value="$2" allow_percent="${3:-true}"
    [[ -z "$value" ]] && return 0
    if [[ "$value" =~ ^[0-9]+[KMGT]?$ || "$value" == infinity ]]; then
        return 0
    fi
    if $allow_percent && [[ "$value" =~ ^[0-9]{1,3}%$ ]] && (( 10#${value%\%} <= 100 )); then
        return 0
    fi
    log_error "${name}: invalid size '${value}' (expected e.g. 24G, 75%, or infinity)"
    exit 1
}

# A fraction ($2/$3) of a size ($1): a percentage stays a percentage, an
# absolute size comes back in M. Empty for "infinity" or a result under 1M.
memory_fraction() {
    local max="$1" mul="$2" div="$3" num suffix
    case "$max" in
        infinity) echo "" ;;
        *%)       echo "$(( 10#${max%\%} * mul / div ))%" ;;
        *)
            num="${max%[KMGT]}"
            suffix="${max#"$num"}"
            num=$(( 10#$num ))
            case "$suffix" in
                K) num=$(( num * 1024 )) ;;
                M) num=$(( num * 1024 * 1024 )) ;;
                G) num=$(( num * 1024 * 1024 * 1024 )) ;;
                T) num=$(( num * 1024 * 1024 * 1024 * 1024 )) ;;
            esac
            num=$(( num * mul / div / 1024 / 1024 ))
            (( num > 0 )) && echo "${num}M" || echo ""
            ;;
    esac
}

# A size ($1) as podman --memory takes it: podman has no percentages, so one
# is resolved against physical RAM here. Empty for no limit.
podman_memory_size() {
    local value="$1" total_kb
    case "$value" in
        ""|infinity) echo "" ;;
        *%)
            total_kb="$(awk '/^MemTotal:/ {print $2; exit}' "${CODEBOX_MEMINFO:-/proc/meminfo}" 2>/dev/null)"
            [[ "$total_kb" =~ ^[0-9]+$ ]] || { echo ""; return 0; }
            echo "$(( total_kb * 10#${value%\%} / 100 / 1024 ))m"
            ;;
        *) echo "$value" ;;
    esac
}

# Why the budget cannot be applied on this host (empty when it can).
memory_budget_unavailable() {
    local cg_root="${CODEBOX_CGROUP_ROOT:-/sys/fs/cgroup}" uid
    uid="$(id -u)"
    if [[ "$OS_TYPE" != "linux" ]]; then
        echo "not supported on ${OS_TYPE}"
    elif [[ ! -f "${cg_root}/cgroup.controllers" ]]; then
        echo "needs cgroup v2"
    elif ! grep -qw memory "${cg_root}/user.slice/user-${uid}.slice/user@${uid}.service/cgroup.controllers" 2>/dev/null; then
        echo "the memory controller is not delegated to your user session"
    elif ! command -v systemctl &>/dev/null || ! systemctl --user show-environment &>/dev/null; then
        echo "no systemd user session"
    elif [[ "$(podman info --format '{{.Host.CgroupManager}}' 2>/dev/null)" != systemd ]]; then
        echo "podman does not use the systemd cgroup manager"
    fi
}

# Write the slice unit if its content changed and apply it, then point
# podman at it. Sets MEMORY_BUDGET_SLICE (empty when no budget applies),
# MEMORY_SESSION_LIMIT (the session's own limit for podman --memory, empty
# for none) and MEMORY_BUDGET_STATUS for the launch summary.
setup_memory_budget() {
    MEMORY_BUDGET_SLICE=""
    MEMORY_SESSION_LIMIT=""
    local slice="${CODEBOX_SLICE:-codebox.slice}"
    local max="${CODEBOX_MEMORY_MAX:-80%}"
    local high="${CODEBOX_MEMORY_HIGH:-}"
    local swap="${CODEBOX_MEMORY_SWAP_MAX:-2G}"
    local session="${CODEBOX_MEMORY_SESSION_MAX:-}"

    if $NO_MEMORY_LIMIT || [[ "$max" == off ]]; then
        MEMORY_BUDGET_STATUS="Memory budget: disabled"
        return 0
    fi
    if [[ ! "$slice" =~ ^[A-Za-z0-9_-]+\.slice$ ]]; then
        log_error "CODEBOX_SLICE: invalid slice name '${slice}' (expected NAME.slice)"
        exit 1
    fi
    check_memory_size CODEBOX_MEMORY_MAX "$max"
    check_memory_size CODEBOX_MEMORY_HIGH "$high"
    check_memory_size CODEBOX_MEMORY_SWAP_MAX "$swap" false
    check_memory_size CODEBOX_MEMORY_SESSION_MAX "$session"
    [[ -z "$high" ]] && high="$(memory_fraction "$max" 9 10)"
    # Half of the throttling threshold when that one is set explicitly, so
    # the default always stays below it; half of the hard limit otherwise
    [[ -z "$session" ]] && session="$(memory_fraction "${CODEBOX_MEMORY_HIGH:-$max}" 1 2)"
    [[ -z "$session" ]] && session="$(memory_fraction "$max" 1 2)"

    local reason
    reason="$(memory_budget_unavailable)"
    if [[ -n "$reason" ]]; then
        log_warn "Shared memory budget not applied: ${reason}"
        MEMORY_BUDGET_STATUS="Memory budget: not applied (${reason})"
        return 0
    fi

    local unit_dir="${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user"
    local unit_file="${unit_dir}/${slice}"
    local -a props=(MemoryAccounting=yes)
    [[ -n "$high" ]] && props+=("MemoryHigh=${high}")
    props+=("MemoryMax=${max}" "MemorySwapMax=${swap}")
    local content
    content="$(
        echo "# Generated by the codebox launchers (ccbox, ocbox, qcbox, cxbox, ompbox)."
        echo "# Shared memory budget for all agent containers. Do not edit: set"
        echo "# CODEBOX_MEMORY_MAX / CODEBOX_MEMORY_HIGH / CODEBOX_MEMORY_SWAP_MAX instead;"
        echo "# the next launch rewrites this file when they change."
        echo "[Unit]"
        echo "Description=Shared memory budget for codebox agent containers"
        echo ""
        echo "[Slice]"
        printf '%s\n' "${props[@]}"
    )"

    if [[ "$(cat "$unit_file" 2>/dev/null)" != "$content" ]]; then
        mkdir -p "$unit_dir"
        printf '%s\n' "$content" > "$unit_file"
        systemctl --user daemon-reload
        # A running slice keeps its old limits until told otherwise
        if systemctl --user is-active --quiet "$slice"; then
            local -a live=("${props[@]}")
            [[ -z "${high}" ]] && live+=("MemoryHigh=infinity")
            systemctl --user set-property --runtime "$slice" "${live[@]}"
        fi
    fi

    MEMORY_BUDGET_SLICE="$slice"
    MEMORY_SESSION_LIMIT="$(podman_memory_size "$session")"
    MEMORY_BUDGET_STATUS="Memory budget: ${slice} (max ${max}${high:+, high ${high}}, swap ${swap}; shared by all sessions${MEMORY_SESSION_LIMIT:+; ${session} per session})"
}

# Render BOX_SPEC + launch command into RUN_ARGS for `podman run`
podman_rt_render() {
    # shellcheck disable=SC2054  # commas are part of the --userns option value
    RUN_ARGS=(
        --rm
        -it
        --name "$CONTAINER_NAME"
        --hostname "$BOX_NAME"
        --userns=keep-id:uid=1000,gid=1000
        -w /workspace
        # Interactive TUI session: keep its output out of the journal
        # (podman's default journald driver would record every redraw,
        # and anything shown on screen, tokens included)
        --log-driver=none
        # Run an init (catatonit) as PID 1 to reap orphans. The harness would
        # otherwise be PID 1 and never reap them: each one stays a zombie and
        # holds a slot of the pids limit (2048 by default) until the container
        # stops, and at the limit every fork fails. Apptainer's --pid already
        # starts a shim init, so its backend needs nothing equivalent.
        --init
    )

    setup_memory_budget
    if [[ -n "$MEMORY_BUDGET_SLICE" ]]; then
        RUN_ARGS+=("--cgroup-parent=${MEMORY_BUDGET_SLICE}")
        [[ -n "$MEMORY_SESSION_LIMIT" ]] && RUN_ARGS+=("--memory=${MEMORY_SESSION_LIMIT}")
    fi

    local entry kind a b c
    for entry in "${BOX_SPEC[@]}"; do
        IFS='|' read -r kind a b c <<< "$entry"
        case "$kind" in
            mount)
                if [[ ",${c}," == *,nolabel,* ]]; then
                    c="${c//nolabel/}"; c="${c#,}"; c="${c%,}"
                    RUN_ARGS+=(-v "${a}:${b}${c:+:$c}")
                else
                    RUN_ARGS+=(-v "${a}:${b}$(vol_flag "$c")")
                fi
                ;;
            env)
                RUN_ARGS+=(-e "${a}=${b}")
                ;;
        esac
    done

    # Firewall needs the netfilter capabilities (Linux only)
    if ! $NO_FIREWALL; then
        RUN_ARGS+=(
            --cap-add=NET_ADMIN
            --cap-add=NET_RAW
        )
    fi

    if $NO_FIREWALL && ! $NEEDS_SHELL; then
        RUN_ARGS+=("$IMAGE_REF" "$HARNESS_CLI" "${EXTRA_ARGS[@]}")
    elif $NO_FIREWALL; then
        RUN_ARGS+=("$IMAGE_REF" /bin/bash -c "${LAUNCH_CMD}")
    else
        # Start with firewall initialization, then run the harness
        RUN_ARGS+=("$IMAGE_REF" /bin/bash -c "sudo /usr/local/bin/init-firewall.sh && ${LAUNCH_CMD}")
    fi
}

podman_rt_exec() {
    # Debug mode: print the podman command
    if [[ -n "${DEBUG}" ]]; then
        echo "DEBUG: podman run command:" >&2
        printf '%q ' podman run "${RUN_ARGS[@]}" >&2
        echo >&2
    fi
    exec podman run "${RUN_ARGS[@]}"
}

# --- Runtime backend: apptainer ---------------------------------------------
# Rootless Apptainer, typically inside a long-lived pod (the pod is the
# "host": its filesystem holds the repos, the harness config and state, and
# a shared store of SIF files converted from the registry images).
#
#   CODEBOX_STATE_DIR    launcher state (default ~/.codebox)
#   CODEBOX_SIF_DIR      SIF store, may be shared by several pods
#                        (default $CODEBOX_STATE_DIR/sifs)
#   CODEBOX_SCRATCH_DIR  optional: when set, a per-session directory under it
#                        is bound at /tmp inside the container, so heavy
#                        writes land on disk instead of the RAM-backed
#                        writable overlay (point it at a node-local volume)
#
# Isolation: Apptainer binds the caller's home, cwd and /tmp by default,
# which is exactly what must not happen here (a session may only see its
# repo and the state the launcher chooses). The backend therefore always
# runs with --no-home, --no-mount tmp,cwd, --cleanenv and its own PID/IPC
# namespaces, then binds the session spec explicitly. --contain is NOT used:
# it would hide what the image ships in /home/coder. Environment variables
# are passed as APPTAINERENV_* exports (survive --cleanenv, and unlike
# --env are not split on commas).

apptainer_rt_check() {
    if ! command -v apptainer &> /dev/null; then
        log_error "apptainer is not installed or not in PATH"
        log_error "Install it (rootless package, not apptainer-suid) or use --runtime podman"
        exit 1
    fi
    CODEBOX_STATE_DIR="${CODEBOX_STATE_DIR:-${HOME}/.codebox}"
    CODEBOX_SIF_DIR="${CODEBOX_SIF_DIR:-${CODEBOX_STATE_DIR}/sifs}"
    CODEBOX_SESSIONS_DIR="${CODEBOX_STATE_DIR}/sessions"
    mkdir -p "$CODEBOX_SIF_DIR" "$CODEBOX_SESSIONS_DIR"
}

# Sessions are tracked with a marker file per launch (Apptainer rewrites its
# own command line, so there is nothing to grep for). A marker names the
# host and PID; it is stale once that PID is gone on this host. Markers from
# another host (a second pod sharing the state dir) cannot be checked and
# are listed as such.
apptainer_rt_list_sessions() {
    local base_name marker name host pid started
    base_name=$(generate_container_name "$WORKSPACE_DIR")
    printf '%-48s %-10s %s\n' "NAME" "STATUS" "STARTED"
    for marker in "${CODEBOX_SESSIONS_DIR}/${base_name}"-*; do
        [[ -f "$marker" ]] || continue
        name=$(basename "$marker")
        IFS=' ' read -r host pid started < "$marker"
        if [[ "$host" != "$(hostname)" ]]; then
            printf '%-48s %-10s %s\n' "$name" "other host" "$started ($host)"
        elif [[ -d "/proc/${pid}" ]]; then
            printf '%-48s %-10s %s\n' "$name" "running" "$started"
        else
            rm -f "$marker"
        fi
    done
}

apptainer_rt_build_image() {
    log_error "--build is not available with the apptainer runtime"
    log_error "Build and push the OCI image with podman (or let CI do it); the SIF is converted from it on first use"
    exit 1
}

# The SIF for a tag lives at $CODEBOX_SIF_DIR/<box>-<tag>.sif. It is
# converted from the registry image when missing (or with --pull), written
# to a temporary name and moved into place so concurrent launchers never
# see a partial file. The conversion unpacks the OCI layers under
# APPTAINER_TMPDIR, which must be a node-local disk (network filesystems
# fail on the hardlink-heavy unpack); only the finished SIF goes to the
# (possibly shared) store.
apptainer_rt_resolve_image() {
    IMAGE_REF="${CODEBOX_SIF_DIR}/${BOX_NAME}-${IMAGE_TAG}.sif"
    local source="docker://${FULL_REGISTRY_IMAGE}:${IMAGE_TAG}"

    if [[ -f "$IMAGE_REF" ]] && ! $FORCE_PULL; then
        log_info "Using SIF: ${IMAGE_REF}"
        return
    fi
    if $USE_LOCAL; then
        log_error "SIF not found: ${IMAGE_REF} (--local given, not pulling)"
        exit 1
    fi

    local tmp="${IMAGE_REF}.$$.tmp"
    log_info "Converting ${source} to ${IMAGE_REF} (first use of this version; this can take a few minutes)"
    if ! apptainer pull --force "$tmp" "$source"; then
        rm -f "$tmp"
        log_error "Failed to pull ${source}"
        exit 1
    fi
    mv -f "$tmp" "$IMAGE_REF"
    log_info "SIF ready: ${IMAGE_REF}"
}

# Render BOX_SPEC + launch command into RUN_ARGS for `apptainer`, and export
# the environment as APPTAINERENV_* variables
apptainer_rt_render() {
    # shellcheck disable=SC2054  # the comma is part of the --no-mount value
    RUN_ARGS=(
        exec
        --userns
        --no-home
        --no-mount tmp,cwd
        --pid
        --ipc
        --cleanenv
        --writable-tmpfs
        --pwd /workspace
    )

    # Per-session scratch bound at /tmp (optional, see the section comment)
    if [[ -n "${CODEBOX_SCRATCH_DIR:-}" ]]; then
        local scratch="${CODEBOX_SCRATCH_DIR}/${CONTAINER_NAME}"
        mkdir -p "$scratch"
        RUN_ARGS+=(--bind "${scratch}:/tmp")
    fi

    local entry kind a b c
    for entry in "${BOX_SPEC[@]}"; do
        IFS='|' read -r kind a b c <<< "$entry"
        case "$kind" in
            mount)
                # nolabel is a Podman/SELinux concern; only "ro" matters here
                if [[ ",${c}," == *,ro,* ]]; then
                    RUN_ARGS+=(--bind "${a}:${b}:ro")
                else
                    RUN_ARGS+=(--bind "${a}:${b}")
                fi
                ;;
            env)
                export "APPTAINERENV_${a}=${b}"
                ;;
        esac
    done

    if ! $NEEDS_SHELL; then
        RUN_ARGS+=("$IMAGE_REF" "$HARNESS_CLI" "${EXTRA_ARGS[@]}")
    else
        RUN_ARGS+=("$IMAGE_REF" /bin/bash -c "${LAUNCH_CMD}")
    fi
}

apptainer_rt_exec() {
    # Session marker (see apptainer_rt_list_sessions). exec keeps our PID.
    echo "$(hostname) $$ $(date '+%Y-%m-%d %H:%M:%S')" > "${CODEBOX_SESSIONS_DIR}/${CONTAINER_NAME}"

    if [[ -n "${DEBUG}" ]]; then
        echo "DEBUG: apptainer command:" >&2
        env | grep '^APPTAINERENV_' | sort >&2
        printf '%q ' apptainer "${RUN_ARGS[@]}" >&2
        echo >&2
    fi
    exec apptainer "${RUN_ARGS[@]}"
}

# Pick the backend (see the header) and bind the rt_* interface to it
select_runtime() {
    local runtime="${RUNTIME_OPT:-${CODEBOX_RUNTIME:-}}"
    if [[ -z "$runtime" ]]; then
        if command -v podman &> /dev/null; then
            runtime="podman"
        elif command -v apptainer &> /dev/null; then
            runtime="apptainer"
        else
            runtime="podman"   # rt_check prints the install hints
        fi
    fi

    case "$runtime" in
        podman)
            RT_HOST_FEATURES=true
            RT_FIREWALL=true
            rt_check()         { podman_rt_check; }
            rt_list_sessions() { podman_rt_list_sessions; }
            rt_build_image()   { podman_rt_build_image; }
            rt_resolve_image() { podman_rt_resolve_image; }
            rt_render()        { podman_rt_render; }
            rt_exec()          { podman_rt_exec; }
            ;;
        apptainer)
            RT_HOST_FEATURES=false
            RT_FIREWALL=false
            rt_check()         { apptainer_rt_check; }
            rt_list_sessions() { apptainer_rt_list_sessions; }
            rt_build_image()   { apptainer_rt_build_image; }
            rt_resolve_image() { apptainer_rt_resolve_image; }
            rt_render()        { apptainer_rt_render; }
            rt_exec()          { apptainer_rt_exec; }
            ;;
        *)
            log_error "Unknown runtime '${runtime}' (expected podman or apptainer)"
            exit 1
            ;;
    esac
    BOX_RUNTIME="$runtime"
}

# --- Host-side features (clipboard, audio, npm-global, GitHub token) --------

# True when SELinux is enforcing on the host. A confined container
# (container_t) is then denied connect() on any unix socket served by a host
# process (Wayland compositor, X server), whatever the label of the socket
# file. CODEBOX_SELINUX_ROOT relocates selinuxfs for the tests.
selinux_enforcing() {
    local enforce="${CODEBOX_SELINUX_ROOT:-/sys/fs/selinux}/enforce"
    [[ "$OS_TYPE" == "linux" && -r "$enforce" && "$(< "$enforce")" == "1" ]]
}

# --- Clipboard image bridge (SELinux enforcing hosts) -----------------------
# The container cannot reach the display server there, so the host fetches
# clipboard images on its behalf. A helper process on the host (started
# here, exits with the session) reads requests from a FIFO in a per-session
# directory shared with the container and answers with files in that
# directory; a `wl-paste` shim mounted in the container speaks the other
# side. The container gets no display access at all. What crosses:
#   - images of the clipboard (CTRL+V), read-only;
#   - the selection: text selected in the harness is written to the host
#     clipboard and primary selection, and the primary selection can be read
#     back (middle-click paste). Harnesses do both with wl-copy/wl-paste as
#     soon as WAYLAND_DISPLAY is set, so the bridge sets it to a name that
#     is not a socket;
#   - never the text of the regular clipboard (what CTRL+C, a password
#     manager... put there): that request is refused.
# Selection text only uses this host's own clipboard, never the SSH socket.
#
# The helper has two sources, tried in this order for every request:
#   1. a clipboard socket forwarded over SSH from the machine the user is
#      typing on (integrations/clipboard-ssh), when something answers on it;
#   2. the clipboard of this host (wl-paste / xclip), when it has a display.
# So a session started on a remote machine pastes the images of whoever is
# connected, and the bridge is also what a headless host uses.

CLIPBOARD_IMAGE_TYPES='image/(png|jpeg|jpg|gif|webp|bmp)'

# The shim mounted as /usr/local/bin/wl-paste and /usr/local/bin/wl-copy in
# the container. It answers the calls harnesses make: wl-paste for images
# (`-l`, `--type image/...`) and for the primary selection (`--primary`,
# middle-click paste), wl-copy for what is selected in the harness. Reading
# the regular clipboard as text fails, like a wl-paste without a display.
clipboard_bridge_shim() {
    cat <<'SHIM'
#!/bin/bash
# codebox clipboard bridge: clipboard access through a helper on the host
dir="${CODEBOX_CLIPBOARD_DIR:-/run/codebox-clipboard}"
[[ -p "${dir}/req" ]] || exit 1
id="$$.${RANDOM}"
op="" type="" primary=false
if [[ "${0##*/}" == wl-copy ]]; then
    text="" has_text=false
    while (( $# )); do
        case "$1" in
            -p|--primary) primary=true ;;
            -c|--clear)   exit 0 ;;
            -t|--type)    shift ;;
            -*)           ;;
            *)            text+="${text:+ }$1"; has_text=true ;;
        esac
        shift
    done
    if $has_text; then
        printf '%s' "$text" > "${dir}/${id}.in"
    else
        head -c 1048576 > "${dir}/${id}.in"
    fi
    op="copy"
    if $primary; then type="primary"; else type="clipboard"; fi
else
    while (( $# )); do
        case "$1" in
            -l|--list-types) op=list ;;
            -t|--type)       type="${2:-}"; shift ;;
            --type=*)        type="${1#*=}" ;;
            -p|--primary)    primary=true ;;
        esac
        shift
    done
    if $primary; then
        # text of the primary selection only
        [[ -z "$op" && ( -z "$type" || "$type" == text/* ) ]] || exit 1
        op="primary" type=""
    elif [[ -z "$op" && -n "$type" ]]; then
        op="get"
    fi
    [[ -n "$op" ]] || exit 1
fi
# The host keeps the FIFO open; if it is gone, opening blocks: give up
if ! timeout 2 bash -c 'printf "%s\n" "$1" > "$2"' _ "${id} ${op} ${type}" "${dir}/req" 2>/dev/null; then
    rm -f "${dir}/${id}.in"
    exit 1
fi
for (( i = 0; i < 120; i++ )); do
    [[ -f "${dir}/${id}.rc" ]] && break
    sleep 0.05
done
rc=1
if [[ -f "${dir}/${id}.rc" ]]; then
    rc=$(< "${dir}/${id}.rc")
    [[ "$rc" =~ ^[0-9]+$ ]] || rc=1
    (( rc == 0 )) && cat "${dir}/${id}.out"
fi
rm -f "${dir}/${id}.rc" "${dir}/${id}.out" "${dir}/${id}.in"
exit "$rc"
SHIM
}

# Forwarded clipboard socket (see docs/usage.md "Pasting Images over SSH")
clipboard_ssh_socket() {
    echo "${CODEBOX_CLIPBOARD_SOCKET:-${XDG_RUNTIME_DIR:+${XDG_RUNTIME_DIR}/codebox-clipboard-ssh.sock}}"
}

# Client for that socket: sends "$2[ $3]" (list | get TYPE) to socket $1 and
# prints the answer. The server replies "ok\n" + payload, or "no\n".
# Exit 0 answered, 1 no such content, 3 nothing reachable on the socket.
CLIPBOARD_SSH_CLIENT='
import socket, sys
path, request = sys.argv[1], " ".join(a for a in sys.argv[2:] if a)
s = socket.socket(socket.AF_UNIX)
s.settimeout(10)
try:
    s.connect(path)
except OSError:
    sys.exit(3)
try:
    s.sendall(request.encode() + b"\n")
    s.shutdown(socket.SHUT_WR)
    chunks = []
    while True:
        chunk = s.recv(65536)
        if not chunk:
            break
        chunks.append(chunk)
except OSError:
    sys.exit(3)
data = b"".join(chunks)
if not data:
    sys.exit(3)
if not data.startswith(b"ok\n"):
    sys.exit(1)
sys.stdout.buffer.write(data[3:])
'
clipboard_ssh_query() {
    local sock
    sock=$(clipboard_ssh_socket)
    [[ -n "$sock" && -S "$sock" ]] || return 3
    command -v python3 > /dev/null 2>&1 || return 3
    python3 -c "$CLIPBOARD_SSH_CLIENT" "$sock" "$@" 2>/dev/null
}

# Answer one request from the best source: $1 local tool (or empty), $2
# list|get, $3 type. The forwarded socket wins whenever something answers.
clipboard_bridge_answer() {
    local tool="$1" op="$2" type="$3" rc=0
    if [[ "$op" == list ]]; then
        clipboard_ssh_query list | grep -E "^${CLIPBOARD_IMAGE_TYPES}\$"
        rc=${PIPESTATUS[0]}
        (( rc == 0 )) && return 0
    else
        clipboard_ssh_query get "$type" || rc=$?
    fi
    (( rc == 3 )) || return "$rc"
    clipboard_bridge_query "$tool" "$op" "$type"
}

# Run one host clipboard query: $1 tool (wl-paste|xclip), $2 list|get, $3 type
clipboard_bridge_query() {
    local tool="$1" op="$2" type="$3"
    case "${tool}:${op}" in
        wl-paste:list) WAYLAND_DISPLAY="$CLIPBOARD_BRIDGE_DISPLAY" timeout 3 wl-paste --list-types 2>/dev/null | grep -E "^${CLIPBOARD_IMAGE_TYPES}\$" ;;
        wl-paste:get)  WAYLAND_DISPLAY="$CLIPBOARD_BRIDGE_DISPLAY" timeout 5 wl-paste --type "$type" 2>/dev/null ;;
        xclip:list)    timeout 3 xclip -selection clipboard -t TARGETS -o 2>/dev/null | grep -E "^${CLIPBOARD_IMAGE_TYPES}\$" ;;
        xclip:get)     timeout 5 xclip -selection clipboard -t "$type" -o 2>/dev/null ;;
        *)             return 1 ;;
    esac
}

# Selection text on the host: $1 tool (or empty), $2 base dir.
# copy: put file $4 on the host selection $3 (clipboard|primary) and keep it
# as the session's last selection. primary: print the host primary
# selection, else that last selection (host without a display, or whose
# clipboard tool cannot answer).
clipboard_bridge_copy() {
    local tool="$1" base="$2" sel="$3" file="$4"
    cp -f "$file" "${base}/host/last-selection"
    case "${tool}:${sel}" in
        wl-paste:clipboard) WAYLAND_DISPLAY="$CLIPBOARD_BRIDGE_DISPLAY" timeout 3 wl-copy < "$file" ;;
        wl-paste:primary)   WAYLAND_DISPLAY="$CLIPBOARD_BRIDGE_DISPLAY" timeout 3 wl-copy --primary < "$file" ;;
        xclip:*)            timeout 3 xclip -selection "$sel" -i < "$file" ;;
    esac > /dev/null 2>&1
    return 0
}
clipboard_bridge_primary() {
    local tool="$1" base="$2" out
    out="${base}/host/primary.$$"
    case "$tool" in
        wl-paste) WAYLAND_DISPLAY="$CLIPBOARD_BRIDGE_DISPLAY" timeout 3 wl-paste --primary --no-newline ;;
        xclip)    timeout 3 xclip -selection primary -o ;;
        *)        false ;;
    esac > "$out" 2>/dev/null
    if [[ ! -s "$out" && -f "${base}/host/last-selection" ]]; then
        cp -f "${base}/host/last-selection" "$out"
    fi
    if [[ -s "$out" ]]; then cat "$out"; rm -f "$out"; return 0; fi
    rm -f "$out"
    return 1
}

# Host side of the bridge: serve requests ("ID list", "ID get TYPE",
# "ID primary", "ID copy clipboard|primary" with the text in ID.in; one
# per line on fd 3) until process $2 (the session) is gone, then remove the
# session directory $1. Everything read from the container is validated,
# and answers are written in a host-only directory and renamed into the
# shared one: the container owns the shared directory, so a file opened
# there by name could be a symlink it planted. For the same reason the text
# to copy is read without following a link (it would otherwise be a way to
# read any host file back through the primary selection).
clipboard_bridge_serve() {
    local base="$1" pid="$2" tool="$3"
    local shared="${base}/shared" id op type tmp rc
    trap '' INT QUIT
    trap 'rm -rf "$base"; exit 0' HUP TERM
    while kill -0 "$pid" 2>/dev/null; do
        id="" op="" type=""
        read -r -t 2 -u 3 id op type || continue
        [[ "$id" =~ ^[0-9]+\.[0-9]+$ ]] || continue
        tmp="${base}/host/${id}"
        rc=0
        case "${op} ${type}" in
            "list ")
                clipboard_bridge_answer "$tool" list "" > "${tmp}.out" || rc=$? ;;
            "get "*)
                [[ "$type" =~ ^${CLIPBOARD_IMAGE_TYPES}$ ]] || continue
                clipboard_bridge_answer "$tool" get "$type" > "${tmp}.out" || rc=$? ;;
            "primary ")
                clipboard_bridge_primary "$tool" "$base" > "${tmp}.out" || rc=$? ;;
            "copy clipboard"|"copy primary")
                : > "${tmp}.out"
                if timeout 2 dd if="${shared}/${id}.in" of="${tmp}.in" iflag=nofollow bs=1M count=1 status=none 2>/dev/null \
                        && [[ -s "${tmp}.in" ]]; then
                    clipboard_bridge_copy "$tool" "$base" "$type" "${tmp}.in"
                else
                    rc=1
                fi
                rm -f "${tmp}.in" ;;
            *)
                continue ;;
        esac
        echo "$rc" > "${tmp}.rc"
        # New files carry the host label; give them the shared directory's
        # (container-readable) one. A no-op failure without SELinux.
        chcon --reference="$shared" "${tmp}.out" "${tmp}.rc" 2>/dev/null || true
        mv -T "${tmp}.out" "${shared}/${id}.out" 2>/dev/null || true
        mv -T "${tmp}.rc" "${shared}/${id}.rc" 2>/dev/null || true
        rm -f "${tmp}.out" "${tmp}.rc"
    done
    rm -rf "$base"
}

# Set up the bridge for this session: $1 Wayland display name (or empty),
# $2 X11 display (or empty; neither on a headless host). Sets
# CLIPBOARD_BRIDGE_TOOL to the local tool in use (empty if none) and
# CLIPBOARD_BRIDGE_NEEDS to the host package that would provide it when it
# is missing. Returns 1 when no source can ever answer.
clipboard_bridge_setup() {
    local wl="$1" x11="$2" tool="" pkg=""
    if [[ -n "$wl" ]]; then
        tool="wl-paste"; pkg="wl-clipboard"
    elif [[ -n "$x11" ]]; then
        tool="xclip"; pkg="xclip"
    fi
    CLIPBOARD_BRIDGE_TOOL="" CLIPBOARD_BRIDGE_NEEDS=""
    if [[ -n "$tool" ]] && ! command -v "$tool" > /dev/null 2>&1; then
        CLIPBOARD_BRIDGE_NEEDS="$pkg"
        tool=""
    fi
    [[ -n "$tool" ]] || command -v python3 > /dev/null 2>&1 || return 1
    [[ -n "$XDG_RUNTIME_DIR" && -d "$XDG_RUNTIME_DIR" && -w "$XDG_RUNTIME_DIR" ]] || return 1

    local base="${XDG_RUNTIME_DIR}/codebox-clipboard/${CONTAINER_NAME}"
    rm -rf "$base"
    mkdir -p "$base" || return 1
    chmod 700 "${XDG_RUNTIME_DIR}/codebox-clipboard" "$base"
    mkdir -m 700 "${base}/shared" "${base}/host" "${base}/shim" || return 1
    mkfifo -m 600 "${base}/shared/req" || return 1
    clipboard_bridge_shim > "${base}/shim/wl-paste"
    chmod 755 "${base}/shim/wl-paste"

    add_mount "${base}/shared" /run/codebox-clipboard
    add_mount "${base}/shim/wl-paste" /usr/local/bin/wl-paste "ro"
    add_mount "${base}/shim/wl-paste" /usr/local/bin/wl-copy "ro"
    # Not a socket: only makes harnesses pick wl-copy/wl-paste (the shim)
    add_env WAYLAND_DISPLAY codebox-clipboard-bridge

    CLIPBOARD_BRIDGE_DISPLAY="$wl"
    # $$ is the launcher, which later execs the runtime and keeps its PID:
    # the helper lives exactly as long as the session.
    (
        exec 3<> "${base}/shared/req" < /dev/null > /dev/null 2>&1
        set +e
        clipboard_bridge_serve "$base" "$$" "$tool"
    ) &
    disown
    CLIPBOARD_BRIDGE_TOOL="$tool"
    return 0
}

# Clipboard/display access for image pasting (CTRL+V)
add_clipboard_mounts() {
    if [[ "$OS_TYPE" == "linux" ]]; then
        # A shell outside the graphical session (SSH, a daemon, a stripped
        # env) can miss $WAYLAND_DISPLAY or carry a stale one while the
        # socket is right there; fall back to the default name, like
        # libwayland's wl_display_connect(NULL).
        local wl_display=""
        if [[ -n "$WAYLAND_DISPLAY" && -n "$XDG_RUNTIME_DIR" && -S "${XDG_RUNTIME_DIR}/${WAYLAND_DISPLAY}" ]]; then
            wl_display="$WAYLAND_DISPLAY"
        elif [[ -n "$XDG_RUNTIME_DIR" && -S "${XDG_RUNTIME_DIR}/wayland-0" ]]; then
            wl_display="wayland-0"
        fi
        local x11_display=""
        if [[ -z "$wl_display" && -n "$DISPLAY" && -d /tmp/.X11-unix ]]; then
            x11_display="$DISPLAY"
        fi
        # Something answering on a forwarded clipboard socket means the
        # user sits at another machine: its clipboard is the one to paste
        local ssh_live=false ssh_rc=0
        clipboard_ssh_query list > /dev/null 2>&1 || ssh_rc=$?
        (( ssh_rc == 3 )) || ssh_live=true
        if [[ -n "$wl_display" ]] && ! selinux_enforcing && ! $ssh_live; then
            # Wayland clipboard access
            add_mount "${XDG_RUNTIME_DIR}/${wl_display}" "${XDG_RUNTIME_DIR}/${wl_display}" "ro,nolabel"
            add_env WAYLAND_DISPLAY "$wl_display"
            add_env XDG_RUNTIME_DIR "$XDG_RUNTIME_DIR"
            CLIPBOARD_STATUS="enabled (Wayland)"
        elif [[ -n "$x11_display" ]] && ! selinux_enforcing && ! $ssh_live; then
            # X11 clipboard access
            add_mount /tmp/.X11-unix /tmp/.X11-unix "ro,nolabel"
            add_env DISPLAY "$x11_display"
            if [[ -f "${HOME}/.Xauthority" ]]; then
                add_mount "${HOME}/.Xauthority" /home/coder/.Xauthority "ro"
            fi
            CLIPBOARD_STATUS="enabled (X11)"
        elif clipboard_bridge_setup "$wl_display" "$x11_display"; then
            # No usable display socket for the container: SELinux denies a
            # confined container the connection (and exporting
            # WAYLAND_DISPLAY/DISPLAY next to a dead socket makes the
            # harness use wl-copy/wl-paste, which fail, instead of the
            # terminal's OSC 52 clipboard), the clipboard that matters is
            # the SSH client's, or this host has no display. Images and the
            # selection go through the bridge; the terminal still gets
            # every copy too (OSC 52).
            local sources=""
            $ssh_live && sources="SSH-forwarded clipboard"
            [[ -n "$CLIPBOARD_BRIDGE_TOOL" ]] && sources="${sources:+${sources}, }host ${CLIPBOARD_BRIDGE_TOOL}"
            if [[ -n "$sources" ]]; then
                CLIPBOARD_STATUS="host bridge: images (${sources}), selection and middle-click paste"
            else
                CLIPBOARD_STATUS="host bridge: selection and middle-click paste; images once a clipboard socket is forwarded over SSH"
            fi
            if [[ -n "$CLIPBOARD_BRIDGE_NEEDS" ]]; then
                log_warn "Pasting images from this machine's clipboard needs ${CLIPBOARD_BRIDGE_NEEDS} installed on the host"
            fi
        elif [[ -n "${wl_display}${x11_display}" ]]; then
            log_warn "Image pasting needs ${CLIPBOARD_BRIDGE_NEEDS:-wl-clipboard} on the host (SELinux blocks the display socket in the container)"
            CLIPBOARD_STATUS="text only, via the terminal (install ${CLIPBOARD_BRIDGE_NEEDS:-wl-clipboard} on the host for images)"
        else
            log_warn "No display server found: clipboard image pasting will not work"
            CLIPBOARD_STATUS="unavailable (no display server)"
        fi
    elif [[ "$OS_TYPE" == "macos" ]]; then
        # macOS: basic X11 support via XQuartz (if available)
        if [[ -n "$DISPLAY" && -d /tmp/.X11-unix ]]; then
            add_mount /tmp/.X11-unix /tmp/.X11-unix "ro,nolabel"
            add_env DISPLAY "$DISPLAY"
            CLIPBOARD_STATUS="enabled (X11)"
        fi
    fi
}

# Mount npm global packages (read-only) if available and not a system directory
add_npm_global_mount() {
    if [[ -n "$NPM_GLOBAL" && "$NPM_GLOBAL" != "/usr" && "$NPM_GLOBAL" != "/usr/local" && -d "$NPM_GLOBAL" ]]; then
        # On macOS, only /Users/* or /private/* paths work with Podman VM
        if [[ "$OS_TYPE" == "macos" ]]; then
            if [[ "$NPM_GLOBAL" == /Users/* || "$NPM_GLOBAL" == /private/* ]]; then
                add_mount "$NPM_GLOBAL" /home/coder/.npm-global "ro"
            else
                log_warn "npm global prefix '$NPM_GLOBAL' not accessible in Podman VM, skipping"
            fi
        else
            add_mount "$NPM_GLOBAL" /home/coder/.npm-global "ro"
        fi
    fi
}

# Print the PAT saved for this project in <workspace>/.codebox/github-token.
# The agent can write to that folder, so the file is not trusted: a symlink
# could point at another project's token (or any host file), and whatever is
# read here ends up in the container's environment.
read_project_pat() {
    local dir="${WORKSPACE_DIR}/.codebox" pat
    local file="${dir}/github-token"
    if [[ -L "$dir" || -L "$file" ]]; then
        log_error "--with-project-pat: symlinks are not accepted: $file"
        return 1
    fi
    if [[ ! -f "$file" ]]; then
        log_error "--with-project-pat: no token file at $file"
        log_error "See 'GitHub Authentication' in docs/usage.md to create it"
        return 1
    fi
    pat="$(<"$file")" || return 1
    if [[ ! "$pat" =~ ^(github_pat_|ghp_)[A-Za-z0-9_]+$ ]]; then
        log_error "--with-project-pat: not a GitHub PAT (github_pat_... or ghp_...): $file"
        return 1
    fi
    if [[ ! -f "${dir}/.gitignore" ]]; then
        log_warn "${dir}/.gitignore is missing: make sure the token cannot be committed (echo '*' > .codebox/.gitignore)"
    fi
    printf '%s' "$pat"
}

# --- GitHub App (--with-github-app) -----------------------------------------
# The session acts on GitHub as a bot, <app>[bot], with a token limited to
# one repository. The App's private key stays on the host: a helper uses it to
# create the token (valid one hour) and to renew it while the session runs.
# The container reads the current token from a read-only directory, through a
# Git credential helper and a gh wrapper. Guide: docs/github-app.md.

GITHUB_API="https://api.github.com"
GITHUB_APP_MOUNT="/run/codebox-github"

# github_api BEARER METHOD PATH [JSON]: the bearer goes through stdin, since
# arguments are visible to every process on the host.
github_api() {
    printf 'Authorization: Bearer %s\n' "$1" | curl -sS --fail-with-body --max-time 20 -X "$2" \
        -H @- -H 'Accept: application/vnd.github+json' ${4:+-d "$4"} "${GITHUB_API}$3"
}

# First value of field $1 (string or number) in the JSON on stdin. Enough for
# the few top-level fields read here, and saves a dependency on jq.
json_first() {
    grep -oE "\"$1\": *(\"[^\"]*\"|[0-9]+)" | head -n 1 | sed -E 's/^"[^"]*": *//; s/"//g'
}

base64url() { base64 | tr -d '\n=' | tr '+/' '-_'; }

# Signed JWT that authenticates as the App itself. $1: App directory.
github_app_jwt() {
    local id now body sig
    id="$(tr -d '[:space:]' < "$1/client-id")" || return 1
    now="$(date +%s)"
    # GitHub allows 10 minutes at most; start in the past for clock drift
    body="$(printf '{"alg":"RS256","typ":"JWT"}' | base64url).$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "$id" | base64url)"
    sig="$(printf '%s' "$body" | openssl dgst -sha256 -sign "$1/private-key.pem" -binary | base64url)"
    [[ -n "$sig" ]] || return 1
    printf '%s.%s' "$body" "$sig"
}

# Write a new token for the repository named $3 to the file $4.
# $1: App directory, $2: installation ID.
github_app_renew() {
    local jwt reply token
    jwt="$(github_app_jwt "$1")" || return 1
    # Without "repositories" the token would cover the whole installation
    if ! reply="$(github_api "$jwt" POST "/app/installations/$2/access_tokens" "{\"repositories\":[\"$3\"]}")"; then
        echo "$reply" >&2
        return 1
    fi
    token="$(json_first token <<< "$reply")"
    [[ -n "$token" ]] || return 1
    # Renamed into place so that a reader never sees a partial token; created
    # in the same directory so that it gets its SELinux label
    (umask 077; printf '%s\n' "$token" > "$4.new") && mv -f "$4.new" "$4"
}

# Host helper: renew the token until process $1 (the session) is gone, then
# revoke it and remove the session directory $2. $3..$5: App directory,
# installation ID, repository name. The loop compares the wall clock instead
# of sleeping until the renewal, as a suspended machine does not count the
# time asleep.
github_app_serve() {
    local pid="$1" base="$2" app_dir="$3" installation="$4" repo="$5"
    local token_file="${base}/shared/token" every="${CODEBOX_GITHUB_RENEW:-2700}" next
    [[ "$every" =~ ^[1-9][0-9]*$ ]] || every=2700
    trap '' INT QUIT
    trap 'github_app_cleanup "$base"; exit 0' HUP TERM
    next=$(( $(date +%s) + every ))
    while kill -0 "$pid" 2>/dev/null; do
        if (( $(date +%s) >= next )); then
            if github_app_renew "$app_dir" "$installation" "$repo" "$token_file"; then
                next=$(( $(date +%s) + every ))
            else
                # The current token still works for a while: keep it and retry
                next=$(( $(date +%s) + (every < 60 ? every : 60) ))
            fi
        fi
        sleep "$(( every < 5 ? 1 : 5 ))"
    done
    github_app_cleanup "$base"
}

github_app_cleanup() {
    [[ -s "$1/shared/token" ]] && github_api "$(<"$1/shared/token")" DELETE /installation/token
    rm -rf "$1"
}

# Print the owner/repo of the workspace's origin remote.
github_app_repo() {
    local url
    url="$(git -C "$WORKSPACE_DIR" config --get remote.origin.url 2>/dev/null)" || url=""
    if [[ "$url" =~ ^(https://([^/@]+@)?github\.com/|git@github\.com:|ssh://git@github\.com/)([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)/?$ ]]; then
        local owner="${BASH_REMATCH[3]}" repo="${BASH_REMATCH[4]%.git}"
        if [[ -n "$repo" && "$repo" != . && "$repo" != .. ]]; then
            echo "${owner}/${repo}"
            return 0
        fi
    fi
    log_error "--with-github-app: the 'origin' remote of $WORKSPACE_DIR is not a GitHub repository"
    return 1
}

# The agent can edit .git/config, hence choose the repository the next
# session gets a token for. So the repository is confirmed once and recorded
# on the host, and a later change is refused. $1: owner/repo.
github_app_confirm_repo() {
    local record="${HOME}/.config/codebox/github-repos/${PROJECT_KEY}" known answer=""
    if [[ -f "$record" ]]; then
        known="$(<"$record")"
        [[ "${known,,}" == "${1,,}" ]] && return 0
        log_error "--with-github-app: this project was confirmed for ${known}, but 'origin' is now ${1}"
        log_error "If you made that change, delete ${record} and launch again"
        return 1
    fi
    if [[ -t 0 ]]; then
        read -rp "Give agents in ${WORKSPACE_DIR} access to the GitHub repository ${1}? [y/N] " answer
    fi
    if [[ ! "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]; then
        log_error "--with-github-app: access to ${1} was not confirmed"
        return 1
    fi
    mkdir -p "$(dirname "$record")" && echo "$1" > "$record"
}

# Print the App directory to use, the most specific first: for this repository
# ($1, owner/repo), for its owner, or the general one.
github_app_dir() {
    local root="${HOME}/.config/codebox/github-apps" name="${GITHUB_APP_NAME:-$BOX_NAME}" dir owner_dir
    if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        log_error "--with-github-app: invalid App name '$name'"
        return 1
    fi
    owner_dir="${root}/${1%%/*}/${name}"
    for dir in "${root}/$1/${name}" "$owner_dir" "${root}/${name}"; do
        [[ -d "$dir" ]] || continue
        # <owner>/ccbox may only hold the Apps of a repository called ccbox
        [[ "$dir" != "$owner_dir" || -e "${dir}/client-id" || -e "${dir}/private-key.pem" ]] || continue
        dir="$(cd -P "$dir" && pwd -P)" || return 1
        github_app_check_dir "$dir" || return 1
        echo "$dir"
        return 0
    done
    log_error "--with-github-app: no App found in ${root}/$1/${name}, ${owner_dir} or ${root}/${name}"
    log_error "See docs/github-app.md to create one"
    return 1
}

github_app_check_dir() {
    local key="$1/private-key.pem" settings entry kind host _
    if [[ ! -f "$1/client-id" || ! -f "$key" || -L "$key" ]]; then
        log_error "--with-github-app: $1 must contain the files client-id and private-key.pem"
        return 1
    fi
    if [[ ! "$(tr -d '[:space:]' < "$1/client-id")" =~ ^Iv[A-Za-z0-9.]+$ ]]; then
        log_error "--with-github-app: $1/client-id does not hold a client ID (it starts with 'Iv'; the App ID is another value)"
        return 1
    fi
    if [[ -n "$(find "$key" \( -perm -040 -o -perm -004 \))" ]]; then
        log_error "--with-github-app: other users can read the private key, run: chmod 600 $key"
        return 1
    fi
    settings="$(cd -P "${HOME}/.config/codebox" && pwd -P)" || return 1
    # The key must not be visible in the container, nor the confirmed
    # repositories writable from it (e.g. when launched from the home directory)
    for entry in "${BOX_SPEC[@]}"; do
        IFS='|' read -r kind host _ <<< "$entry"
        [[ "$kind" == mount && -d "$host" ]] || continue
        host="$(cd -P "$host" && pwd -P)" || return 1
        if [[ "$1/" == "${host%/}/"* || "${settings}/" == "${host%/}/"* ]]; then
            log_error "--with-github-app: the container would see the App's private key or settings, through the mount of ${host}"
            return 1
        fi
    done
}

# Container side, mounted read-only: gh with the current token.
github_app_gh_wrapper() {
    cat <<'SH'
#!/bin/sh
# codebox: run gh with the session's current GitHub App token
unset GITHUB_TOKEN
GH_TOKEN="$(cat /run/codebox-github/token)" || exit 1
export GH_TOKEN
exec /usr/bin/gh "$@"
SH
}

# Container side: hook crediting the user on the commits made by the bot. It
# runs for two events: prepare-commit-msg, which --no-verify does not skip, and
# commit-msg, for a message typed in an editor. An empty message is left empty,
# so that Git still aborts the commit. Git sets GIT_AUTHOR_EMAIL for this hook on a plain commit,
# but not on a merge (always the bot's) nor when it replays a commit (rebase,
# cherry-pick), which may be someone else's and is left alone.
github_app_commit_hook() {
    cat <<'SH'
#!/bin/sh
# codebox: credit the user on the commits made by the GitHub App
grep -qv -e '^#' -e '^[[:space:]]*$' "$1" || exit 0
[ "$2" = merge ] || [ "$GIT_AUTHOR_EMAIL" = "$(git config user.email)" ] || exit 0
exec git interpret-trailers --in-place --if-exists addIfDifferent \
    --trailer "Co-authored-by: $(cat /run/codebox-github/co-author)" "$1"
SH
}

# Set up the session's GitHub App access. Sets GITHUB_APP_STATUS for the
# launch summary. Any problem stops the launch: no fallback to another token.
setup_github_app() {
    local tool full_repo app_dir user_name user_email jwt reply installation slug bot_id
    for tool in git curl openssl; do
        if ! command -v "$tool" > /dev/null 2>&1; then
            log_error "--with-github-app needs '$tool' on the host"
            return 1
        fi
    done
    full_repo="$(github_app_repo)" || return 1
    app_dir="$(github_app_dir "$full_repo")" || return 1
    # Global configuration only: the agent can write to the repository's
    user_name="$(git config --global --get user.name)" || user_name=""
    user_email="$(git config --global --get user.email)" || user_email=""
    if [[ -z "$user_name" || -z "$user_email" ]]; then
        log_error "--with-github-app credits you as co-author: set user.name and user.email with 'git config --global'"
        return 1
    fi
    github_app_confirm_repo "$full_repo" || return 1

    jwt="$(github_app_jwt "$app_dir")" || {
        log_error "--with-github-app: cannot sign with ${app_dir}/private-key.pem"
        return 1
    }
    if ! reply="$(github_api "$jwt" GET /app)"; then
        log_error "--with-github-app: GitHub rejected the App in ${app_dir} (check its client ID and key): $(json_first message <<< "$reply")"
        return 1
    fi
    slug="$(json_first slug <<< "$reply")"
    if ! reply="$(github_api "$jwt" GET "/repos/${full_repo}/installation")"; then
        log_error "--with-github-app: the App ${slug} is not installed on ${full_repo}: $(json_first message <<< "$reply")"
        log_error "Install it from https://github.com/apps/${slug}/installations/new"
        return 1
    fi
    installation="$(json_first id <<< "$reply")"

    # One directory per session, so that each has its own token
    local run_dir="${XDG_RUNTIME_DIR:-}"
    [[ -d "$run_dir" && -w "$run_dir" ]] || run_dir="${CODEBOX_SCRATCH_DIR:-${CODEBOX_STATE_DIR:-${HOME}/.codebox}/run}"
    local base="${run_dir}/codebox-github/${CONTAINER_NAME}"
    (umask 077; mkdir -p "${base}/shared") || return 1
    chmod 700 "${run_dir}/codebox-github" "$base"

    if ! github_app_renew "$app_dir" "$installation" "${full_repo#*/}" "${base}/shared/token"; then
        log_error "--with-github-app: could not get a token for ${full_repo}"
        rm -rf "$base"
        return 1
    fi
    # From here on the helper removes the directory. $$ is the launcher, which
    # later execs the runtime and keeps its PID.
    (
        set +e
        exec < /dev/null > /dev/null 2>&1
        github_app_serve "$$" "$base" "$app_dir" "$installation" "${full_repo#*/}"
    ) &
    disown

    reply="$(github_api "$(<"${base}/shared/token")" GET "/users/${slug}%5Bbot%5D")" || reply=""
    bot_id="$(json_first id <<< "$reply")" || bot_id=""
    if [[ -z "$slug" || -z "$bot_id" ]]; then
        log_error "--with-github-app: could not read the identity of the App's bot"
        return 1
    fi

    printf '%s <%s>\n' "$user_name" "$user_email" > "${base}/shared/co-author"
    github_app_gh_wrapper > "${base}/shared/gh"
    github_app_commit_hook > "${base}/shared/commit-hook"
    chmod 755 "${base}/shared/gh" "${base}/shared/commit-hook"

    # The directory, not the token file: a file mount would keep showing the
    # first token after a rename
    add_mount "${base}/shared" "$GITHUB_APP_MOUNT" "ro"
    add_mount "${base}/shared/gh" /usr/local/bin/gh "ro"

    # Git settings as environment variables: they win over the repository's
    # configuration and over a mounted ~/.gitconfig. The empty helper drops
    # the configured ones. Values must not contain '|' (see BOX_SPEC).
    local -a settings=(
        "credential.https://github.com.helper="
        "credential.https://github.com.helper=!f() { test \"\$1\" = get && echo username=x-access-token && echo \"password=\$(cat ${GITHUB_APP_MOUNT}/token)\"; }; f"
        "user.name=${slug}[bot]"
        "user.email=${bot_id}+${slug}[bot]@users.noreply.github.com"
        "url.https://github.com/.insteadOf=git@github.com:"
        "url.https://github.com/.insteadOf=ssh://git@github.com/"
        # Longer than any rule of the user's gitconfig that forces SSH for
        # https://github.com/, so these win and HTTPS stays HTTPS
        "url.https://github.com/${full_repo%%/*}/.insteadOf=https://github.com/${full_repo%%/*}/"
        "url.https://github.com/${full_repo%%/*}/.pushInsteadOf=https://github.com/${full_repo%%/*}/"
        "commit.gpgSign=false"  # the bot has no signing key
        "tag.gpgSign=false"
        "hook.codebox.event=prepare-commit-msg"
        "hook.codebox.event=commit-msg"
        "hook.codebox.command=${GITHUB_APP_MOUNT}/commit-hook"
    )
    local i
    add_env GIT_CONFIG_COUNT "${#settings[@]}"
    for i in "${!settings[@]}"; do
        add_env "GIT_CONFIG_KEY_$i" "${settings[$i]%%=*}"
        add_env "GIT_CONFIG_VALUE_$i" "${settings[$i]#*=}"
    done
    GITHUB_APP_STATUS="${slug}[bot] on ${full_repo} (App from ${app_dir})"
}

# GitHub token injection, only on request. Sets GH_TOKEN_VALUE and
# GH_TOKEN_SOURCE for the launch summary.
add_github_token() {
    GH_TOKEN_VALUE=""
    GH_TOKEN_SOURCE=""

    $NO_GITHUB && return 0

    local requested=0
    $WITH_PROJECT_PAT && requested=$((requested + 1))
    $WITH_PERSONAL_TOKEN && requested=$((requested + 1))
    $WITH_GITHUB_APP && requested=$((requested + 1))
    [[ -n "$GITHUB_TOKEN" ]] && requested=$((requested + 1))
    if (( requested > 1 )); then
        log_error "Use only one of --with-github-app, --with-project-pat, --with-personal-token and --github-token"
        exit 1
    fi

    if $WITH_GITHUB_APP; then
        setup_github_app || exit 1
    elif $WITH_PROJECT_PAT; then
        # Never fall back to another token: the point is to limit access
        GH_TOKEN_VALUE="$(read_project_pat)" || exit 1
        GH_TOKEN_SOURCE="project PAT"
    elif $WITH_PERSONAL_TOKEN; then
        if command -v gh &>/dev/null && gh auth status &>/dev/null; then
            GH_TOKEN_VALUE=$(gh auth token 2>/dev/null || true)
        fi
        GH_TOKEN_SOURCE="personal token"
        if [[ -z "$GH_TOKEN_VALUE" ]]; then
            log_warn "Personal GitHub token requested but not available"
            log_warn "Run 'gh auth login' on host to authenticate with GitHub"
        fi
    elif [[ -n "$GITHUB_TOKEN" ]]; then
        GH_TOKEN_VALUE="$GITHUB_TOKEN"
        GH_TOKEN_SOURCE="provided"
    fi

    if [[ -n "$GH_TOKEN_VALUE" ]]; then
        add_env GH_TOKEN "$GH_TOKEN_VALUE"
        add_env GITHUB_TOKEN "$GH_TOKEN_VALUE"
    fi
}

# --- Main -------------------------------------------------------------------

box_main() {
    # Parse arguments
    BUILD_ONLY=false
    BUILD_BASE=false
    USE_LOCAL=false
    NO_FIREWALL=true
    NO_CLIPBOARD=false
    NO_GITHUB=false
    WITH_GITHUB_APP=false
    GITHUB_APP_NAME=""
    WITH_PROJECT_PAT=false
    WITH_PERSONAL_TOKEN=false
    GITHUB_TOKEN=""
    WITH_GCLOUD=false
    WITH_GITCONFIG=false
    EXTRA_MOUNTS=()
    LIST_SESSIONS=false
    OPEN_SHELL=false
    SHOW_INSTALL=false
    HARNESS_VERSION=""
    NPM_GLOBAL=""
    RUNTIME_OPT=""
    FORCE_PULL=false
    NO_MEMORY_LIMIT=false
    EXTRA_ARGS=()

    while [[ $# -gt 0 ]]; do
        # Give the harness wrapper first chance at harness-specific flags
        ARG_SHIFT=0
        if harness_parse_arg "$@"; then
            shift "$ARG_SHIFT"
            continue
        fi

        case $1 in
            --build)
                BUILD_ONLY=true
                shift
                ;;
            --build-base)
                BUILD_ONLY=true
                BUILD_BASE=true
                shift
                ;;
            --local)
                USE_LOCAL=true
                shift
                ;;
            "${VERSION_FLAG}")
                HARNESS_VERSION="$2"
                shift 2
                ;;
            "${VERSION_FLAG}"=*)
                HARNESS_VERSION="${1#*=}"
                shift
                ;;
            --with-firewall)
                NO_FIREWALL=false
                shift
                ;;
            --shell)
                OPEN_SHELL=true
                shift
                ;;
            --list-sessions)
                LIST_SESSIONS=true
                shift
                ;;
            --no-clipboard)
                NO_CLIPBOARD=true
                shift
                ;;
            --install)
                SHOW_INSTALL=true
                shift
                ;;
            --npm-global)
                NPM_GLOBAL="$2"
                shift 2
                ;;
            --npm-global=*)
                NPM_GLOBAL="${1#*=}"
                shift
                ;;
            --with-github-app)
                WITH_GITHUB_APP=true
                shift
                ;;
            --with-github-app=*)
                WITH_GITHUB_APP=true
                GITHUB_APP_NAME="${1#*=}"
                shift
                ;;
            --with-project-pat)
                WITH_PROJECT_PAT=true
                shift
                ;;
            --with-personal-token)
                WITH_PERSONAL_TOKEN=true
                shift
                ;;
            --with-github)
                log_error "--with-github was replaced: use --with-project-pat or --with-personal-token"
                exit 1
                ;;
            --no-github)
                NO_GITHUB=true
                shift
                ;;
            --github-token)
                GITHUB_TOKEN="$2"
                shift 2
                ;;
            --github-token=*)
                GITHUB_TOKEN="${1#*=}"
                shift
                ;;
            --with-gcloud)
                # shellcheck disable=SC2034  # read via add_optional_mount indirection
                WITH_GCLOUD=true
                shift
                ;;
            --with-gitconfig)
                # shellcheck disable=SC2034  # read via add_optional_mount indirection
                WITH_GITCONFIG=true
                shift
                ;;
            --mount)
                EXTRA_MOUNTS+=("$2")
                shift 2
                ;;
            --mount=*)
                EXTRA_MOUNTS+=("${1#*=}")
                shift
                ;;
            --runtime)
                RUNTIME_OPT="$2"
                shift 2
                ;;
            --runtime=*)
                RUNTIME_OPT="${1#*=}"
                shift
                ;;
            --pull)
                # shellcheck disable=SC2034  # read by the apptainer backend
                FORCE_PULL=true
                shift
                ;;
            --no-memory-limit)
                NO_MEMORY_LIMIT=true
                shift
                ;;
            --)
                shift
                EXTRA_ARGS=("$@")
                break
                ;;
            -h|--help)
                show_help
                exit 0
                ;;
            *)
                EXTRA_ARGS+=("$1")
                shift
                ;;
        esac
    done

    # Handle --install early (doesn't need a container runtime)
    if $SHOW_INSTALL; then
        show_install_instructions
        exit 0
    fi

    select_runtime
    rt_check

    WORKSPACE_DIR="$(pwd -P)"

    # Handle --list-sessions early (doesn't need image)
    if $LIST_SESSIONS; then
        log_info "Active sessions for: $(basename "$WORKSPACE_DIR")"
        rt_list_sessions
        exit 0
    fi

    if $BUILD_ONLY; then
        rt_build_image
        exit 0
    fi

    # Determine image tag and reference (pulls if needed)
    IMAGE_TAG=$(determine_image_tag)
    rt_resolve_image

    # Prepare mount points
    SESSION_ID=$(generate_session_id)
    CONTAINER_NAME=$(generate_container_name "$WORKSPACE_DIR" "$SESSION_ID")
    # shellcheck disable=SC2034  # PROJECT_KEY is used by the harness hooks
    PROJECT_KEY=$(project_key "$WORKSPACE_DIR")
    GOOGLE_CONFIG_DIR="${HOME}/.config/gcloud"

    # Host-side global config and per-project state (harness-specific)
    harness_ensure_config
    harness_setup_project

    # Auto-detect npm global prefix if not explicitly set
    if [[ -z "$NPM_GLOBAL" ]]; then
        NPM_GLOBAL=$(npm config get prefix 2>/dev/null || echo "")
    fi

    # Session spec: workspace and basic environment
    add_env PROJECT_NAME "$(basename "$WORKSPACE_DIR")"
    # The session's own name (the container name), so a process inside can
    # tell which session it is. Nothing else in the container carries it:
    # the hostname is the launcher's, and Podman fills /run/.containerenv
    # only for privileged containers.
    add_env CODEBOX_SESSION "$CONTAINER_NAME"
    add_mount "$WORKSPACE_DIR" /workspace
    add_env TERM "${TERM:-xterm-256color}"
    add_env LANG "${LANG:-C.UTF-8}"

    # Harness-specific mounts and environment
    harness_mounts
    if [[ -n "${PODMAN_ARGS[*]:-}" ]]; then
        log_error "This ${BOX_NAME} launcher is older than the shared engine (it appends to PODMAN_ARGS)"
        log_error "Update the launcher and box-common.sh together"
        exit 1
    fi

    # Add optional mounts that may not exist on all systems
    add_optional_mount WITH_GCLOUD "${GOOGLE_CONFIG_DIR}/" "/home/coder/.config/gcloud" "ro"
    add_optional_mount WITH_GITCONFIG "${HOME}/.gitconfig" "/home/coder/.gitconfig" "ro"

    # Extra host directories (--mount HOST:CONTAINER[:ro], repeatable): the
    # host side is resolved like the workspace, so symlinked paths mount their
    # real directory; the backend relabels it like any other project mount.
    local extra_spec extra_host extra_container extra_opts
    for extra_spec in "${EXTRA_MOUNTS[@]}"; do
        IFS=: read -r extra_host extra_container extra_opts <<<"$extra_spec"
        if [[ -z "$extra_host" || "$extra_container" != /* ]]; then
            log_error "--mount expects HOST:CONTAINER[:ro] with an absolute container path, got '$extra_spec'"
            exit 1
        fi
        if [[ -n "$extra_opts" && "$extra_opts" != ro ]]; then
            log_error "--mount: unknown option '$extra_opts' in '$extra_spec' (only 'ro' is accepted)"
            exit 1
        fi
        if [[ ! -d "$extra_host" ]]; then
            log_error "--mount: host directory not found: $extra_host"
            exit 1
        fi
        add_mount "$(cd -P "$extra_host" && pwd -P)" "$extra_container" "$extra_opts"
    done

    # Linux-specific mounts and environment variables
    if [[ "$OS_TYPE" == "linux" ]]; then
        # Timezone
        if [[ -f /etc/localtime ]]; then
            add_mount /etc/localtime /etc/localtime "ro,nolabel"
        fi
        add_env TZ "${TZ:-$(cat /etc/timezone 2>/dev/null || timedatectl show -p Timezone --value 2>/dev/null || echo UTC)}"

        # PulseAudio socket for audio support
        if $RT_HOST_FEATURES && [[ -n "$XDG_RUNTIME_DIR" && -S "${XDG_RUNTIME_DIR}/pulse/native" ]]; then
            add_mount "${XDG_RUNTIME_DIR}/pulse/native" "${XDG_RUNTIME_DIR}/pulse/native"
            add_env PULSE_SERVER "unix:${XDG_RUNTIME_DIR}/pulse/native"
        fi
    fi

    # Generic passthrough: forward harness-relevant env vars from host
    : "${ENV_PASSTHROUGH_EXCLUDE_REGEX:=}"
    if [[ -n "$ENV_PASSTHROUGH_REGEX" ]]; then
        while IFS='=' read -r name value; do
            [[ -n "$ENV_PASSTHROUGH_EXCLUDE_REGEX" && "$name" =~ $ENV_PASSTHROUGH_EXCLUDE_REGEX ]] && continue
            add_env "$name" "$value"
        done < <(env | grep -E "$ENV_PASSTHROUGH_REGEX")
    fi

    # Also pass through specific non-prefixed vars if set
    for var in "${ENV_PASSTHROUGH_VARS[@]}"; do
        if [[ -n "${!var}" ]]; then
            add_env "$var" "${!var}"
        fi
    done

    # Desktop-host features: none of these exist when the "host" is a pod
    if $RT_HOST_FEATURES; then
        if ! $NO_CLIPBOARD; then
            add_clipboard_mounts
        fi
        add_npm_global_mount
    else
        NO_CLIPBOARD=true
    fi
    add_github_token

    # Firewall is Linux only, and needs a runtime that can grant NET_ADMIN
    if ! $NO_FIREWALL && ! $RT_FIREWALL; then
        log_error "--with-firewall is not available with the ${BOX_RUNTIME} runtime"
        log_error "Restrict egress at the pod/namespace level instead (see docs/kubernetes.md)"
        exit 1
    fi
    if ! $NO_FIREWALL && [[ "$OS_TYPE" != "linux" ]]; then
        log_warn "Firewall feature is only supported on Linux, ignoring --with-firewall flag"
        NO_FIREWALL=true
    fi

    # Build the launch command; the harness hook may override LAUNCH_CMD
    # (e.g. to wrap in tmux) and set NEEDS_SHELL=true
    LAUNCH_CMD="${HARNESS_CLI} ${EXTRA_ARGS[*]}"
    NEEDS_SHELL=false
    harness_pre_run

    # --shell: drop the harness command (and anything the hook added to it)
    # and start an interactive bash with the exact same container setup
    if $OPEN_SHELL; then
        HARNESS_CLI="/bin/bash"
        EXTRA_ARGS=()
        LAUNCH_CMD="/bin/bash"
        NEEDS_SHELL=false
    fi

    rt_render

    log_info "Starting ${HARNESS_TITLE} container..."
    log_info "Runtime: ${BOX_RUNTIME}"
    log_info "Workspace: $WORKSPACE_DIR"
    log_info "Session: $SESSION_ID"
    log_info "Firewall: $(if $NO_FIREWALL; then echo 'disabled'; else echo 'enabled'; fi)"
    log_info "Clipboard: ${CLIPBOARD_STATUS:-$(if $NO_CLIPBOARD; then echo 'disabled'; else echo 'enabled'; fi)}"
    [[ -n "$MEMORY_BUDGET_STATUS" ]] && log_info "$MEMORY_BUDGET_STATUS"
    harness_log_status
    if $NO_GITHUB; then
        log_info "GitHub: disabled"
    elif $WITH_GITHUB_APP; then
        log_info "GitHub: $GITHUB_APP_STATUS"
    elif [[ -n "$GH_TOKEN_VALUE" ]]; then
        log_info "GitHub: enabled ($GH_TOKEN_SOURCE)"
    else
        log_info "GitHub: no token (use --with-github-app, --with-project-pat or --with-personal-token)"
    fi
    for status in "${OPTIONAL_MOUNT_STATUS[@]}"; do
        log_info "$status"
    done

    rt_exec
}
