#!/bin/bash
###########################################################
# Universal Docker Compose Deployment Utility
#
# Zero hardcoded service names or project paths. Everything —
# services, images, containers — is discovered live from
# `docker compose config` at runtime. Point it at any Compose
# project and the menus adapt automatically.
###########################################################

set -euo pipefail

###########################################################
# GLOBAL CONFIG (infra-level only — nothing project-specific)
###########################################################

DOCKER_USERNAME="${DOCKER_USERNAME:-}"
DOCKER_PASSWORD="${DOCKER_PASSWORD:-}"
REGISTRY_URL="${REGISTRY_URL:-}"
REGISTRY_USERNAME="${REGISTRY_USERNAME:-}"
REGISTRY_PASSWORD="${REGISTRY_PASSWORD:-}"
PUSH_TARGET="${PUSH_TARGET:-}"
IMAGE_DIR="$HOME/docker-images"
LOG_DIR="$HOME/docker-logs"
BACKUP_DIR="$HOME/docker-backups"
TARGETS_FILE="./connectivity-targets.conf"
CREDENTIALS_FILE="$HOME/.deploy-utility.conf"

mkdir -p "$IMAGE_DIR" "$LOG_DIR" "$BACKUP_DIR"

# Load previously-saved registry credentials + deploy scope so they
# don't need re-entering every run. Passwords/tokens ARE stored here
# (file is chmod 600) — this is a deliberate convenience trade-off for
# trusted deploy hosts. Docker's own credential store in
# ~/.docker/config.json is still used by `docker login`; this file is
# just so the script can restore creds into env vars silently on
# startup instead of prompting each time. If you don't want that,
# delete $CREDENTIALS_FILE and re-enter creds each session.
[[ -f "$CREDENTIALS_FILE" ]] && source "$CREDENTIALS_FILE"

# Per-host deploy scope — which services this specific host runs.
# Empty = deploy every service in the compose file (the common case).
# Set to a space-separated subset when this host is only responsible
# for some of the services in a shared compose file, and other hosts
# run the rest. Configured once via Setup > Configure Deploy Scope,
# then persisted to $CREDENTIALS_FILE.
DEPLOY_SERVICES="${DEPLOY_SERVICES:-}"

# CLI flag override — lets you force a push target for a single run
# without changing the saved config, e.g.:
#   ./deploy.sh --push-target=both
for arg in "$@"; do
    case "$arg" in
        --push-target=*) PUSH_TARGET="${arg#*=}" ;;
    esac
done

# Populated by discover_compose_file() — never hardcoded.
COMPOSE_FILE=""
PROJECT_DIR=""
ENV_FILE=""
ENVIRONMENT="prod"

# Session cache: once discovered/selected, prod & dev compose files
# are remembered so "Switch Environment" doesn't re-prompt every time.
COMPOSE_FILE_PROD=""
COMPOSE_FILE_DEV=""

###########################################################
# COLORS / LOGGING
###########################################################

C_RESET="\033[0m"; C_RED="\033[31m"; C_GREEN="\033[32m"
C_YELLOW="\033[33m"; C_BLUE="\033[34m"

info()    { echo -e "${C_BLUE}[INFO]${C_RESET}  $*"; }
success() { echo -e "${C_GREEN}[ OK ]${C_RESET}  $*"; }
warn()    { echo -e "${C_YELLOW}[WARN]${C_RESET}  $*"; }
error()   { echo -e "${C_RED}[FAIL]${C_RESET}  $*"; }

pause() { echo ""; read -rp "Press Enter to continue..."; }

confirm() {
    local msg="$1"
    read -rp "$(echo -e "${C_YELLOW}${msg} [y/N]: ${C_RESET}")" REPLY
    [[ "$REPLY" =~ ^[Yy]$ ]]
}

banner() {
    clear
    echo "========================================================"
    echo "        Universal Docker Compose Deployment Utility"
    echo "========================================================"
    echo "Environment : $ENVIRONMENT"
    echo "Project Dir : ${PROJECT_DIR:-<not selected>}"
    echo "Compose     : ${COMPOSE_FILE:-<not selected>}"
    echo "Env File    : ${ENV_FILE:-<not selected>}"
    echo "Registry    : ${REGISTRY_URL:-Docker Hub} (${DOCKER_USERNAME:-<not set — see Setup>})"
    echo "Deploy Scope: ${DEPLOY_SERVICES:-<all services on this host>}"
    echo "========================================================"
    echo ""
}

###########################################################
# CORE DISCOVERY — the single source of truth for everything
###########################################################

# Finds compose-like files under a directory (default: current dir,
# depth-limited so it doesn't wander into node_modules/.git/etc).
find_compose_candidates() {
    local search_dir="${1:-.}"
    find "$search_dir" -maxdepth 2 \
        \( -iname "docker-compose.yml" -o -iname "docker-compose.yaml" \
           -o -iname "compose.yml"     -o -iname "compose.yaml" \
           -o -iname "docker-compose.*.yml" -o -iname "docker-compose.*.yaml" \) \
        -not -path "*/node_modules/*" -not -path "*/.git/*" 2>/dev/null | sort -u
}

# Interactive picker over discovered candidates. Prints the chosen
# absolute-ish path to stdout (caller captures via command substitution).
pick_compose_file() {
    local prompt_label="$1"
    local candidates=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && candidates+=("$line")
    done < <(find_compose_candidates .)

    if [[ ${#candidates[@]} -eq 0 ]]; then
        error "No docker-compose.yml / compose.yaml files found under $(pwd)." >&2
        read -rp "Enter path to a compose file manually: " manual >&2
        echo "$manual"
        return
    fi

    if [[ ${#candidates[@]} -eq 1 ]]; then
        echo "${candidates[0]}"
        return
    fi

    echo "Multiple compose files found — select the one for [$prompt_label]:" >&2
    local i=1
    for c in "${candidates[@]}"; do
        echo "  $i. $c" >&2
        i=$((i + 1))
    done
    read -rp "Enter number: " num >&2
    if [[ "$num" =~ ^[0-9]+$ ]] && (( num >= 1 && num <= ${#candidates[@]} )); then
        echo "${candidates[$((num - 1))]}"
    else
        error "Invalid selection." >&2
        echo ""
    fi
}

# Sets COMPOSE_FILE / PROJECT_DIR / ENV_FILE for the current $ENVIRONMENT.
# Caches prod/dev picks separately so switching back and forth doesn't
# re-prompt once both have been chosen this session.
discover_compose_file() {
    # Pass force=1 to bypass the session cache — used by the "Re-select
    # Compose Project" menu option so re-picking actually re-prompts.
    local force="${1:-0}"
    local cache_var="COMPOSE_FILE_${ENVIRONMENT^^}"
    [[ "$force" == "1" ]] && printf -v "$cache_var" '%s' ""
    local cached="${!cache_var:-}"

    if [[ -n "$cached" && -f "$cached" ]]; then
        COMPOSE_FILE="$cached"
    else
        # Fast path: standard naming convention (docker-compose.yml for prod,
        # docker-compose.dev.yml for dev) — skips prompting when present.
        # Falls back to interactive discovery for any other project layout.
        local conventional
        [[ "$ENVIRONMENT" == "dev" ]] && conventional="./docker-compose.dev.yml" || conventional="./docker-compose.yml"

        if [[ -f "$conventional" ]]; then
            COMPOSE_FILE="$conventional"
        else
            COMPOSE_FILE=$(pick_compose_file "$ENVIRONMENT")
        fi
        [[ -z "$COMPOSE_FILE" || ! -f "$COMPOSE_FILE" ]] && { error "No valid compose file selected."; return 1; }
        printf -v "$cache_var" '%s' "$COMPOSE_FILE"
    fi

    PROJECT_DIR=$(cd "$(dirname "$COMPOSE_FILE")" && pwd)
    if [[ "$ENVIRONMENT" == "dev" && -f "$PROJECT_DIR/.env.dev" ]]; then
        ENV_FILE="$PROJECT_DIR/.env.dev"
    else
        ENV_FILE="$PROJECT_DIR/.env"
    fi

    # Storage lives ADJACENT to this project's compose file, not under
    # $HOME — keeps images/logs/backups from different projects on the
    # same machine from ever mixing together, and puts everything one
    # `ls` away from the compose file instead of scattered in $HOME.
    IMAGE_DIR="$PROJECT_DIR/.deploy-data/images"
    LOG_DIR="$PROJECT_DIR/.deploy-data/logs"
    BACKUP_DIR="$PROJECT_DIR/.deploy-data/backups"
    mkdir -p "$IMAGE_DIR" "$LOG_DIR" "$BACKUP_DIR"
}

# Compose wrapper — always pins -f and --project-directory so behavior
# doesn't depend on the shell's current working directory.
dc() {
    docker compose -f "$COMPOSE_FILE" --project-directory "$PROJECT_DIR" "$@"
}

# Returns the live list of services for the current COMPOSE_FILE.
# THIS is what replaces every hardcoded service array.
get_services() {
    dc config --services 2>/dev/null
}

# Numbered picker built from get_services() — always current, never stale.
# Given an image ref like "user/name:v1.0.1", lists every tag that
# actually exists locally for that same repo — used when the exact
# resolved ref isn't found, so "skipped" comes with "here's what IS
# available" instead of leaving you to guess why.
list_local_tags_for_repo() {
    local ref="$1"
    local repo="${ref%%:*}"
    docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep "^${repo}:" || true
}

select_service() {
    local services=()
    while IFS= read -r s; do [[ -n "$s" ]] && services+=("$s"); done < <(get_services)

    if [[ ${#services[@]} -eq 0 ]]; then
        error "No services found in $COMPOSE_FILE." >&2
        echo ""
        return
    fi

    echo "Select a service:" >&2
    local i=1
    for s in "${services[@]}"; do
        echo "  $i. $s" >&2
        i=$((i + 1))
    done
    read -rp "Enter number: " num >&2
    if [[ "$num" =~ ^[0-9]+$ ]] && (( num >= 1 && num <= ${#services[@]} )); then
        echo "${services[$((num - 1))]}"
    else
        echo ""
    fi
}

# HOST-WIDE picker — unlike select_service() (scoped to this project's
# compose file), this lists EVERY container on the host, across every
# project. Needed for force-kill/force-remove, since a runaway or stuck
# container might not even belong to the project currently selected.
select_any_container() {
    local include_stopped="${1:-false}"
    local ps_flag=""
    [[ "$include_stopped" == "true" ]] && ps_flag="-a"

    local containers=()
    while IFS= read -r c; do [[ -n "$c" ]] && containers+=("$c"); done \
        < <(docker ps $ps_flag --format '{{.Names}} ({{.Image}}, {{.Status}})' 2>/dev/null)

    if [[ ${#containers[@]} -eq 0 ]]; then
        error "No containers found on this host." >&2
        echo ""
        return
    fi

    echo "Containers on this host (ALL projects, not just this one):" >&2
    local i=1
    for c in "${containers[@]}"; do
        echo "  $i. $c" >&2
        i=$((i + 1))
    done
    read -rp "Enter number: " num >&2
    if [[ "$num" =~ ^[0-9]+$ ]] && (( num >= 1 && num <= ${#containers[@]} )); then
        # strip the " (image, status)" suffix, keep just the name
        echo "${containers[$((num - 1))]}" | awk '{print $1}'
    else
        echo ""
    fi
}

# Resolves the actual running/created container name for a service —
# no assumed naming convention, asks Docker directly.
get_container_name() {
    local svc="$1"
    local cid
    cid=$(dc ps -a -q "$svc" 2>/dev/null | head -n1)
    [[ -z "$cid" ]] && { echo ""; return 1; }
    docker inspect -f '{{.Name}}' "$cid" 2>/dev/null | sed 's#^/##'
}

# Resolves the configured image reference for a service. Prefers jq
# (exact, keyed lookup). Fallback path was previously broken: it
# positionally paired `config --services` with `config --images`, but
# those two commands can output different orders/lengths, silently
# misaligning services to wrong images (silent cause of "images
# missing after transfer" on hosts without jq).
#
# Also handles build-only services that don't declare an `image:` in
# the compose file — for those, Docker auto-tags as
# <project>-<service>:latest, which we return as a last-resort
# fallback so save/bundle still picks them up.
get_service_image() {
    local svc="$1"
    local ref=""

    if command -v jq >/dev/null 2>&1; then
        ref=$(dc config --format json 2>/dev/null \
              | jq -r --arg s "$svc" '.services[$s].image // empty')
    else
        # Fallback without jq: for THIS specific service only, awk-scan
        # the resolved config for its 'image:' line. Not positional —
        # each service is looked up by name independently, so a missing
        # or extra image line can no longer misalign anything.
        ref=$(dc config 2>/dev/null | awk -v s="$svc" '
            /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { curr=$1; gsub(":","",curr); next }
            curr==s && /^    image:/ {
                sub(/^[ \t]*image:[ \t]*/, "")
                # Strip optional surrounding quotes
                gsub(/^["'"'"']|["'"'"']$/, "")
                print
                exit
            }
        ')
    fi

    if [[ -n "$ref" ]]; then
        echo "$ref"
        return
    fi

    # Build-only service with no image: field. Docker Compose auto-tags
    # the built image as <normalized-project>-<service>:latest. Project
    # name comes from COMPOSE_PROJECT_NAME (if set) or the basename of
    # PROJECT_DIR, lowercased and stripped of characters Docker forbids.
    # Compose v2 uses '-' as the separator, Compose v1 used '_' — try
    # both so builds from older toolchains still resolve.
    local project="${COMPOSE_PROJECT_NAME:-$(basename "$PROJECT_DIR")}"
    project="${project,,}"
    project="${project//[^a-z0-9_-]/}"
    for sep in - _; do
        local guess="${project}${sep}${svc}:latest"
        if docker image inspect "$guess" >/dev/null 2>&1; then
            echo "$guess"
            return
        fi
    done
    echo ""
}

# Best-effort detection of a Postgres-backed service, without assuming
# any particular service is named "db". Used by backup/restore.
is_postgres_service() {
    local svc="$1"
    local name; name=$(get_container_name "$svc")
    [[ -z "$name" ]] && return 1
    docker exec "$name" printenv POSTGRES_USER >/dev/null 2>&1
}

# Best-effort detection of a Postgres-backed service. Honors DEPLOY_SERVICES:
# if this host only runs a subset of services, we don't want to iterate
# through services that live elsewhere trying `docker exec` on containers
# that don't exist here. Only scans services this host actually runs.
find_postgres_service() {
    while IFS= read -r s || [[ -n "$s" ]]; do
        [[ -n "$s" ]] && is_postgres_service "$s" && { echo "$s"; return; }
    done < <(scoped_services_list | tr ' ' '\n')
    echo ""
}

require_project() {
    if [[ -z "$COMPOSE_FILE" ]]; then
        warn "No project selected yet."
        discover_compose_file
    fi
}

# Returns the list of services this host is scoped to deploy — either
# the user-configured subset ($DEPLOY_SERVICES) or every service in the
# compose file when scope is unset. Used by every deploy/redeploy/stop
# path so a single compose file can drive different subsets on
# different hosts without needing separate files.
scoped_services_list() {
    if [[ -n "$DEPLOY_SERVICES" ]]; then
        echo "$DEPLOY_SERVICES"
    else
        get_services | tr '\n' ' '
    fi
}

# Extracts the registry host from an image reference. Returns empty
# for docker.io shorthand (e.g. "postgres:15" or "myuser/myapp:v1").
# A host is anything before the first "/" that looks host-shaped:
# contains a "." or ":", or is literally "localhost".
image_registry_host() {
    local ref="$1"
    [[ -z "$ref" ]] && { echo ""; return; }
    local first="${ref%%/*}"
    if [[ "$first" == *.* || "$first" == *:* || "$first" == "localhost" ]]; then
        echo "$first"
    else
        echo ""
    fi
}

# True if the service should be treated as one we own — meaning it's
# legitimate to publish to Docker Hub under our namespace. Two ways:
#   (a) the service has a `build:` section in the CURRENT compose file
#       (dev compose) — obvious signal we build it ourselves; OR
#   (b) the image ref itself lives under our DOCKER_USERNAME namespace
#       on Hub (e.g. mgawade04/p9ekyc-frontend:latest). This lets Push
#       Images work from the prod compose too — prod compose has no
#       build: sections, but the image refs still identify our images.
# Third-party images (postgres:15-alpine, minio/minio) match neither
# and are correctly skipped from Hub push.
service_is_built_locally() {
    local svc="$1"
    if command -v jq >/dev/null 2>&1; then
        if dc config --format json 2>/dev/null \
            | jq -e --arg s "$svc" '.services[$s].build != null' >/dev/null 2>&1; then
            return 0
        fi
    else
        if dc config 2>/dev/null | awk -v s="$svc" '
                /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { curr=$1; gsub(":","",curr) }
                curr==s && /^    build:/ { found=1; exit }
                END { exit !found }
            '; then
            return 0
        fi
    fi
    # Fallback: check the image ref namespace. If it starts with our
    # Docker Hub username, it's ours regardless of which compose file
    # we happen to be reading right now.
    if [[ -n "$DOCKER_USERNAME" ]]; then
        local ref; ref=$(get_service_image "$svc")
        [[ "$ref" == "$DOCKER_USERNAME/"* ]] && return 0
    fi
    return 1
}

# Checks if we already have a working auth entry for a specific
# registry host in ~/.docker/config.json — replaces the old grep-based
# check which false-positived on partial matches (e.g. "10.0.0.1:5000"
# grep-matching an unrelated entry that just happened to contain those
# digits). Uses jq for an exact key lookup when available.
docker_already_logged_in() {
    local host="${1:-index.docker.io}"
    local cfg="$HOME/.docker/config.json"
    [[ -f "$cfg" ]] || return 1
    if command -v jq >/dev/null 2>&1; then
        # An entry exists AND has a non-empty auth token
        jq -e --arg h "$host" \
            '(.auths[$h] // empty) | select(.auth != null and .auth != "" or .identitytoken != null)' \
            "$cfg" >/dev/null 2>&1
    else
        # Fallback: look for the exact quoted key. Not perfect but
        # much less error-prone than substring-matching whole file.
        grep -q "\"$host\"[[:space:]]*:" "$cfg" 2>/dev/null
    fi
}

switch_environment() {
    [[ "$ENVIRONMENT" == "prod" ]] && ENVIRONMENT="dev" || ENVIRONMENT="prod"
    discover_compose_file
    success "Switched to $ENVIRONMENT — compose: $COMPOSE_FILE"
}

# Detects the versioning trap: if the compose file's image: lines
# hardcode a tag (like ':latest' or ':v1.0.0') instead of substituting
# an env variable (like ':${APP_TAG:-latest}' or ':${TAG}'), then any
# TAG=v1.2.3 passed to `docker compose up` is silently ignored and the
# service always deploys whatever the hardcoded tag currently resolves
# to on the registry. Release Management becomes theatre in that case:
# the script records 'deployed v1.2.3', Docker actually pulled ':latest'.
#
# Returns the count of image: lines that hardcode a tag. Prints each
# affected service to stderr. Zero if all image: lines are variable-
# driven (safe) or if the file uses only `build:` (dev — inapplicable).
check_hardcoded_image_tags() {
    require_project
    local hardcoded=0
    local raw_yaml
    # Use the raw file, NOT `dc config` — dc config resolves all
    # variables, which is exactly what we're trying to detect BEFORE
    # resolution. The check has to run against the pre-resolution text.
    [[ -f "$COMPOSE_FILE" ]] || return 0
    raw_yaml=$(cat "$COMPOSE_FILE")
    while IFS= read -r line; do
        # Only image: lines that have a tag AND no ${...} substitution
        # anywhere in the value. Lines with :${TAG} or :${APP_TAG:-x}
        # are the SAFE pattern and don't count.
        if [[ "$line" =~ ^[[:space:]]+image:[[:space:]]*(.+)$ ]]; then
            local val="${BASH_REMATCH[1]}"
            # Strip inline comments and quotes
            val="${val%%#*}"
            val="${val## }"; val="${val%% }"
            val="${val#\"}"; val="${val%\"}"
            val="${val#\'}"; val="${val%\'}"
            # If the ref has no colon, it defaults to :latest implicitly (also bad)
            # If the ref has a colon and no ${, tag is hardcoded (bad)
            # If the ref contains ${, tag is variable-driven (good) — skip
            if [[ "$val" != *'${'* ]]; then
                hardcoded=$((hardcoded + 1))
                echo "  hardcoded: $val" >&2
            fi
        fi
    done <<< "$raw_yaml"
    return $hardcoded
}

# Prints a prominent warning during deploy/promote flows if hardcoded
# tags are found — doesn't block, just makes the trap visible.
warn_if_hardcoded_tags() {
    local out
    out=$(check_hardcoded_image_tags 2>&1)
    local n=$?
    if [[ $n -gt 0 ]]; then
        echo ""
        warn "========================================================"
        warn "  VERSIONING TRAP DETECTED in $COMPOSE_FILE"
        warn "  $n image line(s) hardcode a tag (e.g. ':latest'):"
        echo "$out" | grep '^  hardcoded:'
        warn ""
        warn "  Because these image: lines don't reference \${TAG} or"
        warn "  similar, TAG=<version> passed to 'docker compose up' is"
        warn "  IGNORED and Docker always pulls whatever tag is hardcoded."
        warn ""
        warn "  Effect: Release Management (promote/rollback) records"
        warn "  version numbers, but actual deploys always converge on"
        warn "  the hardcoded tag. Rollback pulls whatever ':latest' is"
        warn "  RIGHT NOW, not what was running when you rolled back to."
        warn ""
        warn "  Fix (one edit per line): change"
        warn "    image: mgawade04/p9ekyc-frontend:latest"
        warn "  to:"
        warn "    image: mgawade04/p9ekyc-frontend:\${APP_TAG:-latest}"
        warn "  then set APP_TAG=<version> in your .env at deploy time."
        warn "========================================================"
        echo ""
    fi
}

# Configure which services this HOST is responsible for deploying.
# This is what lets a single compose file work across multiple hosts:
# the same docker-compose.yml lists all services, but on each host you
# scope down to just the ones this host should actually run. Every
# deploy/redeploy/stop/pull command below honors this scope. Empty
# scope = deploy everything, which is the right default when one host
# runs the whole compose file.
configure_deploy_scope() {
    require_project
    local all_services=()
    while IFS= read -r s; do
        [[ -n "$s" ]] && all_services+=("$s")
    done < <(get_services)

    if [[ ${#all_services[@]} -eq 0 ]]; then
        error "No services discovered in $COMPOSE_FILE."
        return 1
    fi

    echo ""
    echo "Services in this compose file ($COMPOSE_FILE):"
    local i=1
    for s in "${all_services[@]}"; do
        # Mark the currently-scoped services so the user can see
        # what's already selected without re-reading the config file.
        local marker=" "
        [[ -n "$DEPLOY_SERVICES" ]] && [[ " $DEPLOY_SERVICES " == *" $s "* ]] && marker="*"
        echo "  $marker $i. $s"
        i=$((i + 1))
    done
    echo ""
    echo "Current scope: ${DEPLOY_SERVICES:-<all services>}"
    echo ""
    echo "Enter numbers of services this HOST should deploy (space-separated),"
    echo "or leave blank / type 'all' to deploy every service on this host."
    echo "  Single-host setup    -> leave blank (deploys everything)."
    echo "  Multi-host setup     -> pick just the services this host runs;"
    echo "                          other hosts pick the rest, using the same compose file."
    read -rp "Selection: " picks

    if [[ -z "$picks" || "$picks" == "all" ]]; then
        DEPLOY_SERVICES=""
        info "Scope cleared — this host will deploy ALL services."
    else
        local chosen=()
        for p in $picks; do
            if [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= ${#all_services[@]} )); then
                chosen+=("${all_services[$((p - 1))]}")
            else
                warn "Skipping invalid entry: $p"
            fi
        done
        if [[ ${#chosen[@]} -eq 0 ]]; then
            error "No valid services selected — scope unchanged."
            return 1
        fi
        DEPLOY_SERVICES="${chosen[*]}"
        success "This host will deploy: $DEPLOY_SERVICES"
    fi
    save_all_registry_config
}

###########################################################
# SETUP / DIAGNOSTICS
###########################################################

check_prerequisites() {
    info "Checking prerequisites..."; echo ""
    local ok=1
    if command -v docker >/dev/null 2>&1; then
        success "Docker installed: $(docker --version)"
    else
        error "Docker is not installed."; ok=0
    fi
    if docker compose version >/dev/null 2>&1; then
        success "Docker Compose plugin installed."
    else
        error "Docker Compose plugin missing."; ok=0
    fi
    if docker info >/dev/null 2>&1; then
        success "Docker daemon is running."
    else
        error "Docker daemon not running / no permission."; ok=0
    fi
    if command -v jq >/dev/null 2>&1; then
        success "jq installed (precise image-name lookups enabled)."
    else
        warn "jq not installed — falling back to positional matching for image lookups. 'apt install jq' recommended."
    fi

    require_project
    if [[ -n "$COMPOSE_FILE" ]]; then
        success "Compose file: $COMPOSE_FILE"
        [[ -f "$ENV_FILE" ]] && success "$ENV_FILE found." || warn "$ENV_FILE not found — see Environment menu."
        local svc_count; svc_count=$(get_services | wc -l)
        success "Discovered $svc_count service(s): $(get_services | tr '\n' ' ')"
        if [[ -n "$DEPLOY_SERVICES" ]]; then
            success "Deploy scope on THIS host: $DEPLOY_SERVICES"
            info "(Deploy/Redeploy/Stop/Restart will only touch these services on this host.)"
        else
            info "Deploy scope: <all services> — set via Setup > Configure Deploy Scope if this host runs only some services from the compose file."
        fi
        # Non-blocking versioning-trap check.
        check_hardcoded_image_tags >/dev/null 2>&1
        local hc_count=$?
        if [[ $hc_count -gt 0 ]]; then
            warn "$hc_count image line(s) hardcode their tag — TAG=<version> at deploy time will be IGNORED for those."
            warn "Run 'compose_validate' or trigger any deploy to see the full trap explanation."
        else
            success "All image: tags are variable-driven (no versioning trap)."
        fi
    else
        error "No compose project selected."; ok=0
    fi
    echo ""
    [[ $ok -eq 1 ]] && success "Prerequisites look good." || error "Fix the items above."
}

compose_validate() {
    require_project
    # Use per-run temp files so two users running this on the same
    # host don't clobber each other's output.
    local out_file err_file
    out_file=$(mktemp --suffix=.yml)
    err_file=$(mktemp --suffix=.log)
    info "Resolving $COMPOSE_FILE with $ENV_FILE ..."
    if dc --env-file "$ENV_FILE" config > "$out_file" 2> "$err_file"; then
        success "Compose file is valid. Resolved config: $out_file"
        info "Tip: grep it for leftover '\${' to catch unresolved variables."
    else
        error "Compose file failed to resolve:"; cat "$err_file"
        rm -f "$out_file"
    fi
    rm -f "$err_file"
}

ssl_check_expiry() {
    require_project
    read -rp "Directory to scan for certs [${PROJECT_DIR}]: " ssl_dir
    ssl_dir="${ssl_dir:-$PROJECT_DIR}"
    [[ -d "$ssl_dir" ]] || { error "$ssl_dir not found."; return 1; }
    info "Scanning $ssl_dir for certificates..."
    echo ""
    local found=0
    while IFS= read -r -d '' f; do
        [[ "$f" == *key* ]] && continue
        found=1
        local end_date; end_date=$(openssl x509 -enddate -noout -in "$f" 2>/dev/null | cut -d= -f2)
        [[ -z "$end_date" ]] && { warn "$f — not a certificate."; continue; }
        local end_epoch now_epoch days_left
        end_epoch=$(date -d "$end_date" +%s 2>/dev/null || echo 0)
        now_epoch=$(date +%s)
        days_left=$(( (end_epoch - now_epoch) / 86400 ))
        if [[ $days_left -lt 0 ]]; then
            echo -e "  ${C_RED}EXPIRED${C_RESET}   $f ($end_date)"
        elif [[ $days_left -lt 30 ]]; then
            echo -e "  ${C_YELLOW}EXPIRING${C_RESET}  $f ($days_left days left)"
        else
            echo -e "  ${C_GREEN}OK${C_RESET}        $f ($days_left days left)"
        fi
    done < <(find "$ssl_dir" -type f \( -name "*.pem" -o -name "*.crt" \) -print0 2>/dev/null)
    [[ $found -eq 0 ]] && warn "No .crt/.pem files found under $ssl_dir"
}

connectivity_check() {
    if [[ ! -f "$TARGETS_FILE" ]]; then
        warn "$TARGETS_FILE not found — creating a template."
        cat > "$TARGETS_FILE" <<'EOF'
# name,host,port,path (path optional — blank = TCP-only check)
EOF
        info "Edit $TARGETS_FILE and add targets, then run this again."
        return
    fi
    info "Running connectivity checks from $TARGETS_FILE ..."; echo ""
    printf "%-18s %-30s %-8s %-8s %-8s %-8s\n" "NAME" "HOST" "PORT" "DNS" "TCP" "HTTP"
    echo "--------------------------------------------------------------------------"
    while IFS=',' read -r name host port path; do
        [[ -z "$name" || "$name" == \#* ]] && continue
        name=$(echo "$name" | xargs); host=$(echo "$host" | xargs)
        port=$(echo "$port" | xargs); path=$(echo "$path" | xargs)
        local dns_result="FAIL"; getent hosts "$host" >/dev/null 2>&1 && dns_result="OK"
        local tcp_result="FAIL"; timeout 5 bash -c "echo > /dev/tcp/$host/$port" 2>/dev/null && tcp_result="OK"
        local http_result="SKIP"
        if [[ "$tcp_result" == "OK" && -n "$path" ]]; then
            local code; code=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 8 "https://${host}:${port}${path}" 2>/dev/null || echo "000")
            [[ "$code" == "000" ]] && http_result="TIMEOUT" || http_result="$code"
        fi
        local color="$C_GREEN"
        [[ "$dns_result" == "FAIL" || "$tcp_result" == "FAIL" || "$http_result" == "TIMEOUT" ]] && color="$C_RED"
        printf "${color}%-18s %-30s %-8s %-8s %-8s %-8s${C_RESET}\n" "$name" "$host" "$port" "$dns_result" "$tcp_result" "$http_result"
    done < "$TARGETS_FILE"
}

menu_setup() {
    while true; do
        banner
        echo "SETUP & DIAGNOSTICS"
        echo "--------------------------------------"
        echo "Run these BEFORE deploying, or when something's not working:"
        echo "  1-2 check the tool + compose file are valid."
        echo "  3   checks certs won't expire on you unexpectedly."
        echo "  4   toggles which compose file/env everything below uses."
        echo "  5   tests network reachability to hosts you list yourself"
        echo "      in connectivity-targets.conf (e.g. partner APIs, DB server)."
        echo "  6   re-picks the compose file if auto-detection guessed wrong."
        echo "  7   one place for ALL registry logins (Hub, internal, or both)."
        echo "  8   pins which services THIS host deploys. Leave empty when one"
        echo "      host runs the whole compose file. Set to a subset when"
        echo "      multiple hosts share the same compose file (e.g. 'app' here"
        echo "      and 'db minio' on another host)."
        echo "--------------------------------------"
        echo "1. Check Prerequisites"
        echo "2. Validate Compose Config"
        echo "3. Check SSL Certificate Expiry"
        echo "4. Switch Environment (currently: $ENVIRONMENT)"
        echo "5. Connectivity Check"
        echo "6. (Re)select Compose Project"
        echo "7. Configure Registry Credentials (Hub + Internal Registry + Push Target)"
        echo "8. Configure Deploy Scope (currently: ${DEPLOY_SERVICES:-<all services>})"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) check_prerequisites ;;
            2) compose_validate ;;
            3) ssl_check_expiry ;;
            4) switch_environment ;;
            5) connectivity_check ;;
            6) discover_compose_file 1 ;;
            7) configure_registry_credentials ;;
            8) configure_deploy_scope ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

###########################################################
# BUILD — delegates entirely to `docker compose build`, so
# build context / Dockerfile path always come from the
# Compose file itself, never from a script-side path map.
###########################################################

get_version() {
    read -rp "Version tag [latest]: " VERSION
    VERSION=${VERSION:-latest}
}

###########################################################
# VERSION TRACKING — makes "what's actually running" and
# "what was running before" both answerable, and stops
# deploys from silently defaulting to the 'latest' moving
# target, which is what makes rollback impossible.
###########################################################

version_history_file() { echo "$PROJECT_DIR/.deploy-version-history.tsv"; }

# Suggests the next patch version based on the last tag recorded for
# the CURRENT environment. v1.2.3 -> v1.2.4. Falls back to v1.0.0 if
# there's no history yet, or repeats the last tag as-is if it isn't
# semver-shaped (can't auto-bump something like "build-42").
get_next_version() {
    local hist; hist=$(version_history_file)
    local last_tag=""
    [[ -f "$hist" ]] && last_tag=$(awk -F'\t' -v env="$ENVIRONMENT" '$2==env {t=$3} END{print t}' "$hist")
    if [[ -z "$last_tag" ]]; then
        echo "v1.0.0"; return
    fi
    if [[ "$last_tag" =~ ^v?([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
        echo "v${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.$(( ${BASH_REMATCH[3]} + 1 ))"
    else
        echo "$last_tag"
    fi
}

# Appends one line to this project's version history: timestamp, env,
# tag, note (deploy/redeploy/promote/rollback). This file is what
# makes rollback and "show deployed versions" possible — nothing else
# tracks this anywhere.
record_deployed_version() {
    local tag="$1" note="${2:-deploy}"
    local hist; hist=$(version_history_file)
    printf "%s\t%s\t%s\t%s\n" "$(date '+%Y-%m-%d %H:%M:%S')" "$ENVIRONMENT" "$tag" "$note" >> "$hist"
}

# Stricter version prompt used specifically at deploy/redeploy time —
# suggests the next version instead of defaulting blank input to
# 'latest', and requires explicit confirmation if you insist on
# 'latest' anyway, since that's exactly what makes rollback impossible.
get_version_for_deploy() {
    local hist; hist=$(version_history_file)
    local last=""
    [[ -f "$hist" ]] && last=$(awk -F'\t' -v env="$ENVIRONMENT" '$2==env {t=$3} END{print t}' "$hist")
    local suggested; suggested=$(get_next_version)
    info "Last deployed to $ENVIRONMENT: ${last:-<none recorded yet>}"
    read -rp "Version to deploy [suggested: $suggested]: " VERSION
    VERSION="${VERSION:-$suggested}"
    if [[ "$VERSION" == "latest" ]]; then
        warn "'latest' is a moving target — if anything gets pushed as 'latest' later,"
        warn "you lose the ability to redeploy exactly what's running right now."
        confirm "Use 'latest' anyway?" || return 1
    fi
}

# Detects whether ANY service in the current compose file has a build:
# key — lets Build warn proactively instead of running and reporting
# "no services to build" after the fact (e.g. prod using image-only
# services while dev builds locally).
# Build only ever makes sense against the dev compose file (the one
# with `build:` sections) — regardless of which environment is
# currently selected for deploy/logs/etc. This switches context to
# dev.yaml for the duration of a build only, then restores whatever
# was active before, with zero prompting either way.
use_dev_compose_for_build() {
    local dev_file="./docker-compose.dev.yml"
    if [[ ! -f "$dev_file" ]]; then
        error "docker-compose.dev.yml not found — cannot build. (Expected at $dev_file)"
        return 1
    fi
    _SAVED_COMPOSE_FILE="$COMPOSE_FILE"
    _SAVED_PROJECT_DIR="$PROJECT_DIR"
    COMPOSE_FILE="$dev_file"
    PROJECT_DIR=$(cd "$(dirname "$dev_file")" && pwd)
}

restore_compose_context() {
    [[ -n "${_SAVED_COMPOSE_FILE:-}" ]] && COMPOSE_FILE="$_SAVED_COMPOSE_FILE"
    [[ -n "${_SAVED_PROJECT_DIR:-}" ]] && PROJECT_DIR="$_SAVED_PROJECT_DIR"
    unset _SAVED_COMPOSE_FILE _SAVED_PROJECT_DIR
}

# Direct `docker compose build` call — deliberately does NOT go through
# the dc() wrapper, which always adds --project-directory "$PROJECT_DIR".
# That override changes how Compose resolves relative build: context
# paths versus its normal default (relative to the compose file's own
# location) — which is very likely why builds were picking up the wrong
# context. This restores the old, predictable behavior: Compose reads
# docker-compose.dev.yml and resolves every build context exactly the
# way it would if you'd run this command by hand from that folder.
#
# Normal Docker layer caching applies here (fast, as expected) — the
# context-resolution fix above is what actually solved the stale-build
# problem. Forcing --no-cache on every build was unnecessary and slow;
# if a build ever needs to be forced clean, run it manually with
# --no-cache rather than paying that cost on every single build.
dc_dev_build() {
    docker compose -f "$COMPOSE_FILE" build "$@"
}

build_menu_single() {
    use_dev_compose_for_build || return 1
    local svc; svc=$(select_service)
    if [[ -z "$svc" ]]; then
        error "Invalid selection."
        restore_compose_context
        return 1
    fi
    get_version
    info "Building $svc (tag: $VERSION) via docker-compose.dev.yml..."
    TAG="$VERSION" dc_dev_build "$svc" && success "$svc built." || error "$svc build failed."
    restore_compose_context
}

build_all() {
    use_dev_compose_for_build || return 1
    get_version
    info "Building all discovered services (tag: $VERSION) via docker-compose.dev.yml..."
    TAG="$VERSION" dc_dev_build && success "All services built (tag: $VERSION)." || error "Build failed."
    restore_compose_context
}

build_and_push() {
    build_all
    docker_login_check
    use_dev_compose_for_build || return 1
    info "Pushing all services..."
    TAG="$VERSION" dc push && success "Build & Push completed." || error "Push failed."
    restore_compose_context
}

# Ensures dev is active before a build+deploy combo runs — unlike the
# standalone Build option (which silently borrows dev.yaml then puts
# things back), this one ACTUALLY deploys afterward, so it needs to be
# genuinely sitting on dev, not just briefly borrowing it.
ensure_dev_for_combo() {
    if [[ "$ENVIRONMENT" != "dev" ]]; then
        warn "Build & Deploy only makes sense in dev (prod uses pre-built images, never builds)."
        confirm "Switch to dev now and continue?" || return 1
        switch_environment
        [[ "$ENVIRONMENT" != "dev" ]] && { error "Still not on dev — aborting."; return 1; }
    fi
    return 0
}

build_and_deploy_all() {
    require_project
    ensure_dev_for_combo || return 1
    get_version
    info "Building all services (tag: $VERSION) and deploying..."
    TAG="$VERSION" dc_dev_build && TAG="$VERSION" dc up -d \
        && success "Built & deployed all services." || error "Build & Deploy failed."
}

build_and_deploy_one() {
    require_project
    ensure_dev_for_combo || return 1
    local svc; svc=$(select_service)
    [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
    get_version
    info "Building $svc (tag: $VERSION) and redeploying it..."
    TAG="$VERSION" dc_dev_build "$svc" && TAG="$VERSION" dc up -d --force-recreate "$svc" \
        && success "$svc built & deployed." || error "Build & Deploy failed for $svc."
}

# Shows exactly what folder each service will actually build FROM,
# resolved by Compose itself (not guessed) — so you can visually
# confirm it's pointing at the right folder ("the old way") before
# committing to a build, instead of trusting it blindly.
show_build_contexts() {
    use_dev_compose_for_build || return 1
    echo "RESOLVED BUILD CONTEXTS (from $COMPOSE_FILE, project dir: $PROJECT_DIR)"
    echo "--------------------------------------------------------"
    if command -v jq >/dev/null 2>&1; then
        docker compose -f "$COMPOSE_FILE" config --format json 2>/dev/null \
            | jq -r '.services | to_entries[] | select(.value.build != null) |
                     "\(.key)\n  context:    \(.value.build.context)\n  dockerfile: \(.value.build.dockerfile // "Dockerfile")\n"'
    else
        info "jq not installed — using awk to pair each context with its service name (install jq for a more robust parse)."
        docker compose -f "$COMPOSE_FILE" config 2>/dev/null | awk '
            # Top-level service name: exactly 2-space indent, "name:" with nothing after it
            /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {
                svc = $1; gsub(":", "", svc)
            }
            /context:/ {
                line = $0; sub(/^[ \t]*context:[ \t]*/, "", line)
                print svc " -> " line
            }
        '
    fi
    restore_compose_context
}

menu_build() {
    while true; do
        banner
        echo "BUILD"
        echo "--------------------------------------"
        echo "Build-only options always use docker-compose.dev.yml regardless"
        echo "of which environment is active above, then restore your context."
        echo "Build & Deploy options (4-5) are the dev inner-loop shortcut —"
        echo "they switch you to dev if needed, then build AND start it in"
        echo "one step, so you don't need Build then Deployment separately."
        echo "Not sure the build context is right? Use option 6 first."
        echo "--------------------------------------"
        echo "1. Build Single Service"
        echo "2. Build All Services"
        echo "3. Build & Push All"
        echo "4. Build & Deploy All (dev)"
        echo "5. Build & Deploy Single Service (dev)"
        echo "6. Show Resolved Build Contexts (verify before building)"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) build_menu_single ;;
            2) build_all ;;
            3) build_and_push ;;
            4) build_and_deploy_all ;;
            5) build_and_deploy_one ;;
            6) show_build_contexts ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

###########################################################
# REGISTRY
###########################################################

# --- Registry login for a specific profile: "hub" or "internal" ---
# hub creds:      DOCKER_USERNAME   / DOCKER_PASSWORD    (docker.io)
# internal creds: REGISTRY_USERNAME / REGISTRY_PASSWORD  (at REGISTRY_URL)
registry_login() {
    local target="$1"
    local user_var pass_var host label
    if [[ "$target" == "hub" ]]; then
        user_var="DOCKER_USERNAME"; pass_var="DOCKER_PASSWORD"; host=""; label="Docker Hub"
    else
        user_var="REGISTRY_USERNAME"; pass_var="REGISTRY_PASSWORD"; host="$REGISTRY_URL"; label="internal registry ($REGISTRY_URL)"
        if [[ -z "$REGISTRY_URL" ]]; then
            error "PUSH_TARGET includes 'internal' but REGISTRY_URL is not set. Run Setup > Configure Registry Credentials."
            return 1
        fi
    fi

    local user="${!user_var}" pass="${!pass_var:-}"
    # Skip the login only if a valid auth entry ACTUALLY exists for
    # this exact registry host — old code did a plain grep and would
    # false-positive on any partial substring match in config.json.
    if [[ -n "$user" ]] && docker_already_logged_in "${host:-index.docker.io}"; then
        return 0
    fi
    [[ -z "$user" ]] && read -rp "$label username: " user
    if [[ -z "$pass" ]]; then
        warn "No stored password/token for $label — asking once."
        read -rsp "$label password or token: " pass
        echo ""
    fi

    echo "$pass" | docker login ${host:+"$host"} -u "$user" --password-stdin || { error "Login to $label failed."; return 1; }

    printf -v "$user_var" '%s' "$user"
    printf -v "$pass_var" '%s' "$pass"
    if ! grep -q "^${pass_var}=" "$CREDENTIALS_FILE" 2>/dev/null; then
        confirm "Save $label credentials so you're never asked again?" && save_all_registry_config
    fi
    return 0
}

save_all_registry_config() {
    {
        [[ -n "${DOCKER_USERNAME:-}" ]]   && echo "DOCKER_USERNAME=\"$DOCKER_USERNAME\""
        [[ -n "${DOCKER_PASSWORD:-}" ]]   && echo "DOCKER_PASSWORD=\"$DOCKER_PASSWORD\""
        [[ -n "${REGISTRY_URL:-}" ]]      && echo "REGISTRY_URL=\"$REGISTRY_URL\""
        [[ -n "${REGISTRY_USERNAME:-}" ]] && echo "REGISTRY_USERNAME=\"$REGISTRY_USERNAME\""
        [[ -n "${REGISTRY_PASSWORD:-}" ]] && echo "REGISTRY_PASSWORD=\"$REGISTRY_PASSWORD\""
        [[ -n "${PUSH_TARGET:-}" ]]       && echo "PUSH_TARGET=\"$PUSH_TARGET\""
        # Persisted per-host so a single compose file can drive
        # different subsets on different hosts.
        [[ -n "${DEPLOY_SERVICES:-}" ]]   && echo "DEPLOY_SERVICES=\"$DEPLOY_SERVICES\""
    } > "$CREDENTIALS_FILE"
    chmod 600 "$CREDENTIALS_FILE"
    success "Saved to $CREDENTIALS_FILE (mode 600)."
}

# Called before any pull/deploy/redeploy. Logs into every DISTINCT
# registry that ANY service in the current compose file actually
# points at — not just the one the REGISTRY_URL flag happens to be
# set to. This fixes the case where a compose file legitimately mixes
# hosts (e.g. app pulled from internal registry, postgres pulled from
# Docker Hub) — old code would only auth to one and the other would
# fail with a confusing 401.
docker_login_check() {
    local -A seen=()
    local host ref
    while IFS= read -r svc || [[ -n "$svc" ]]; do
        [[ -z "$svc" ]] && continue
        ref=$(get_service_image "$svc")
        [[ -z "$ref" ]] && continue
        host=$(image_registry_host "$ref")
        [[ -z "$host" ]] && host="index.docker.io"
        [[ -n "${seen[$host]:-}" ]] && continue
        seen[$host]=1
        if [[ "$host" == "index.docker.io" ]]; then
            registry_login hub || warn "Docker Hub login failed — Hub-hosted images may fail to pull."
        elif [[ "$host" == "$REGISTRY_URL" ]]; then
            registry_login internal || warn "Internal registry login failed — internal images may fail to pull."
        else
            warn "Service '$svc' points to registry '$host' which isn't configured in Setup > Registry Credentials — pull will be attempted anonymously."
        fi
    done < <(scoped_services_list | tr ' ' '\n')
}

# One place to configure BOTH profiles + which one(s) push targets.
# Run once per server; --push-target=... on the command line can
# override PUSH_TARGET for a single run without touching the saved file.
# Masks a secret for display — shows presence + length hint but not
# the value itself. Never echo the raw password/token to the terminal.
_mask_secret() {
    local s="$1"
    if [[ -z "$s" ]]; then
        echo "<not set>"
    else
        # Show only that it's set; length hint is fine, value isn't.
        echo "<set, ${#s} chars>"
    fi
}

# Compact status view of every credential slot the script tracks. Used
# by the submenu header so you always see what's configured before
# picking what to change.
_show_credentials_state() {
    echo "Current credential state:"
    printf "  %-24s : %s\n" "Docker Hub username"   "${DOCKER_USERNAME:-<not set>}"
    printf "  %-24s : %s\n" "Docker Hub token"      "$(_mask_secret "${DOCKER_PASSWORD:-}")"
    printf "  %-24s : %s\n" "Internal registry URL" "${REGISTRY_URL:-<not set>}"
    printf "  %-24s : %s\n" "Internal reg. username" "${REGISTRY_USERNAME:-<not set>}"
    printf "  %-24s : %s\n" "Internal reg. token"   "$(_mask_secret "${REGISTRY_PASSWORD:-}")"
    printf "  %-24s : %s\n" "Push target"           "${PUSH_TARGET:-both (default)}"
}

# Individual field editors — each one changes ONE thing and saves.
# The point is: rotating a token shouldn't force you through 5 prompts.
_edit_hub_username() {
    read -rp "New Docker Hub username [${DOCKER_USERNAME:-none set}]: " v
    [[ -n "$v" ]] && { DOCKER_USERNAME="$v"; save_all_registry_config; success "Docker Hub username updated."; } \
                  || info "Unchanged."
}

_edit_hub_token() {
    warn "Use a Docker Hub ACCESS TOKEN (not your account password):"
    warn "  https://hub.docker.com/settings/security"
    read -rsp "New Docker Hub token (blank = keep existing): " v; echo ""
    if [[ -n "$v" ]]; then
        DOCKER_PASSWORD="$v"
        save_all_registry_config
        # Clear any stale Docker CLI session so the new token is
        # actually used next time — otherwise `docker login` sees a
        # cached session and skips re-authenticating.
        docker logout >/dev/null 2>&1 || true
        success "Docker Hub token updated (existing session cleared, will re-auth on next push/pull)."
    else
        info "Unchanged."
    fi
}

_edit_registry_url() {
    echo "Current: ${REGISTRY_URL:-<not set>}"
    read -rp "New internal registry URL (e.g. 10.204.30.X:5000, blank = keep): " v
    if [[ -n "$v" ]]; then
        REGISTRY_URL="$v"
        save_all_registry_config
        success "Internal registry URL updated to: $REGISTRY_URL"
    else
        info "Unchanged."
    fi
}

_edit_registry_username() {
    [[ -z "$REGISTRY_URL" ]] && { warn "Internal registry URL isn't set — set it first."; return; }
    read -rp "New internal registry username [${REGISTRY_USERNAME:-none set}]: " v
    [[ -n "$v" ]] && { REGISTRY_USERNAME="$v"; save_all_registry_config; success "Internal registry username updated."; } \
                  || info "Unchanged."
}

_edit_registry_token() {
    [[ -z "$REGISTRY_URL" ]] && { warn "Internal registry URL isn't set — set it first."; return; }
    read -rsp "New internal registry password/token (blank = keep existing): " v; echo ""
    if [[ -n "$v" ]]; then
        REGISTRY_PASSWORD="$v"
        save_all_registry_config
        docker logout "$REGISTRY_URL" >/dev/null 2>&1 || true
        success "Internal registry token updated (session cleared, will re-auth on next push/pull)."
    else
        info "Unchanged."
    fi
}

_edit_push_target() {
    echo "Push Target — where does 'Push Images' / 'Build & Push' send images?"
    echo "  1. hub only"
    echo "  2. internal only"
    echo "  3. both"
    read -rp "Select [current: ${PUSH_TARGET:-both}]: " target_choice
    case "$target_choice" in
        1) PUSH_TARGET="hub" ;;
        2) PUSH_TARGET="internal" ;;
        3) PUSH_TARGET="both" ;;
        *) info "Unchanged."; return ;;
    esac
    save_all_registry_config
    success "Push target updated to: $PUSH_TARGET"
}

# Full walkthrough — the old behavior. Useful for first-time setup or
# when you want to reconfirm everything in one pass.
_configure_registry_walkthrough() {
    echo "-- Docker Hub (used when PUSH_TARGET includes 'hub') --"
    read -rp "Docker Hub username [${DOCKER_USERNAME:-none set}]: " input
    DOCKER_USERNAME="${input:-$DOCKER_USERNAME}"
    warn "Use a Docker Hub ACCESS TOKEN, not your account password: https://hub.docker.com/settings/security"
    read -rsp "Docker Hub password/token (blank = keep existing): " input_pw; echo ""
    [[ -n "$input_pw" ]] && DOCKER_PASSWORD="$input_pw"

    echo ""
    echo "-- Internal Registry (used when PUSH_TARGET includes 'internal') --"
    read -rp "Internal registry URL, e.g. 10.204.30.X:5000 [${REGISTRY_URL:-none set}]: " input_url
    REGISTRY_URL="${input_url:-$REGISTRY_URL}"
    if [[ -n "$REGISTRY_URL" ]]; then
        read -rp "Internal registry username [${REGISTRY_USERNAME:-none set}]: " input_ru
        REGISTRY_USERNAME="${input_ru:-$REGISTRY_USERNAME}"
        read -rsp "Internal registry password/token (blank = keep existing): " input_rp; echo ""
        [[ -n "$input_rp" ]] && REGISTRY_PASSWORD="$input_rp"
    fi

    echo ""
    echo "-- Push Target — where does 'Push Images' / 'Build & Push' actually send images? --"
    echo "  1. hub only"
    echo "  2. internal only"
    echo "  3. both"
    read -rp "Select [current: ${PUSH_TARGET:-both}]: " target_choice
    case "$target_choice" in
        1) PUSH_TARGET="hub" ;;
        2) PUSH_TARGET="internal" ;;
        3) PUSH_TARGET="both" ;;
        *) PUSH_TARGET="${PUSH_TARGET:-both}" ;;
    esac

    save_all_registry_config
}

# Nuclear reset — wipes stored credentials from BOTH the script's conf
# file AND Docker CLI's session store. Use when rotating out a
# compromised token, decommissioning a deploy host, or just cleaning
# up before handing the box to someone else.
_clear_all_credentials() {
    warn "This will forget ALL saved registry credentials for this deploy script,"
    warn "AND run 'docker logout' against Docker Hub and (if set) the internal registry."
    warn "You'll need to re-enter credentials on next push/pull."
    confirm "Clear everything?" || return
    DOCKER_USERNAME=""
    DOCKER_PASSWORD=""
    REGISTRY_USERNAME=""
    REGISTRY_PASSWORD=""
    # REGISTRY_URL kept — that's config, not a secret. Push target
    # kept for the same reason. Change those explicitly if wanted.
    docker logout >/dev/null 2>&1 || true
    [[ -n "$REGISTRY_URL" ]] && docker logout "$REGISTRY_URL" >/dev/null 2>&1 || true
    # Rewrite the conf file with only the non-secret bits left.
    save_all_registry_config
    success "Cleared. Registry URL and push target were kept — change those explicitly if needed."
}

# Entry point (menu wiring below stays the same — this replaces the
# old single-shot walkthrough with a per-field submenu).
configure_registry_credentials() {
    while true; do
        banner
        echo "REGISTRY CREDENTIALS"
        echo "--------------------------------------"
        _show_credentials_state
        echo ""
        echo "Change one field, or run the full walkthrough:"
        echo "  1. Docker Hub username"
        echo "  2. Docker Hub token"
        echo "  3. Internal registry URL"
        echo "  4. Internal registry username"
        echo "  5. Internal registry token"
        echo "  6. Push target (hub / internal / both)"
        echo "  7. Full walkthrough (prompt for everything)"
        echo "  8. Clear ALL credentials (docker logout + forget saved creds)"
        echo "  0. Done"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) _edit_hub_username ;;
            2) _edit_hub_token ;;
            3) _edit_registry_url ;;
            4) _edit_registry_username ;;
            5) _edit_registry_token ;;
            6) _edit_push_target ;;
            7) _configure_registry_walkthrough ;;
            8) _clear_all_credentials ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

# Resolves PUSH_TARGET into an array of profiles to push to.
resolve_push_targets() {
    case "${PUSH_TARGET:-both}" in
        hub)      echo "hub" ;;
        internal) echo "internal" ;;
        both)     echo "hub"; echo "internal" ;;
        *)        echo "hub" ;;
    esac
}

###########################################################
# RELEASE MANAGEMENT — promote a tested dev build to a real
# version, roll back to a previous one, and see ground truth
# of what's actually running vs. what history says was deployed.
###########################################################

# Takes the images CURRENTLY BUILT in dev (no rebuild — what you
# tested is exactly what ships), tags them with a real version
# number, and pushes that immutable tag. This is the answer to
# "how do I know what the final build is": promotion is an
# explicit, recorded action, not an implicit side effect of a push.
promote_to_production() {
    require_project
    local dev_file="./docker-compose.dev.yml"
    [[ -f "$dev_file" ]] || { error "docker-compose.dev.yml not found — nothing to promote from."; return 1; }

    local saved_compose="$COMPOSE_FILE" saved_dir="$PROJECT_DIR"
    COMPOSE_FILE="$dev_file"
    PROJECT_DIR=$(cd "$(dirname "$dev_file")" && pwd)

    local target_env="prod"
    local saved_env="$ENVIRONMENT"
    ENVIRONMENT="$target_env"   # so get_next_version()/history lookups target prod specifically
    local suggested; suggested=$(get_next_version)

    echo "Promoting the currently BUILT (local) dev images to a new $target_env"
    echo "release. No rebuild happens — what you tested is exactly what ships."
    read -rp "New version tag for $target_env [suggested: $suggested]: " new_tag
    new_tag="${new_tag:-$suggested}"
    if [[ "$new_tag" == "latest" ]]; then
        error "Refusing to promote as 'latest' — pick a real version so rollback stays possible."
        ENVIRONMENT="$saved_env"; COMPOSE_FILE="$saved_compose"; PROJECT_DIR="$saved_dir"
        return 1
    fi

    local targets=(); while IFS= read -r t; do targets+=("$t"); done < <(resolve_push_targets)
    local usable_targets=()
    for t in "${targets[@]}"; do
        registry_login "$t" && usable_targets+=("$t") || warn "$t login failed — skipping it."
    done
    if [[ ${#usable_targets[@]} -eq 0 ]]; then
        error "No usable push target — cannot promote."
        ENVIRONMENT="$saved_env"; COMPOSE_FILE="$saved_compose"; PROJECT_DIR="$saved_dir"
        return 1
    fi

    local failed=()
    local skipped_hub=()
    while IFS= read -r svc || [[ -n "$svc" ]]; do
        [[ -z "$svc" ]] && continue
        local source_ref; source_ref=$(get_service_image "$svc")
        if [[ -z "$source_ref" ]] || ! docker image inspect "$source_ref" >/dev/null 2>&1; then
            warn "$svc: no local dev build found — run Build first. Skipped."
            continue
        fi
        # BUGFIX: old code used '%%:*' which is greedy — for a ref like
        # '10.0.0.1:5000/user/app:v1' it stripped everything after the
        # FIRST colon and left '10.0.0.1' as the short name. Use single
        # '%' (non-greedy from end) so only the tag is stripped, then
        # take everything after the last '/' for the short name.
        local repo="${source_ref%:*}"
        local short="${repo##*/}"
        # Third-party images (postgres:15-alpine, minio/minio) shouldn't
        # get our project version tag pasted on. postgres's version IS
        # '15-alpine', not 'v1.0.0'. Keep their original tag when we
        # mirror them to the internal registry.
        local original_tag="${source_ref##*:}"
        [[ "$original_tag" == "$source_ref" ]] && original_tag="latest"
        local is_ours=0
        service_is_built_locally "$svc" && is_ours=1
        for t in "${usable_targets[@]}"; do
            if [[ "$t" == "hub" && $is_ours -eq 0 ]]; then
                skipped_hub+=("$svc")
                continue
            fi
            local new_ref
            if [[ "$t" == "hub" ]]; then
                new_ref="$DOCKER_USERNAME/$short:$new_tag"
            elif [[ $is_ours -eq 1 ]]; then
                # Our image, internal registry -> promotion version tag
                new_ref="$REGISTRY_URL/$short:$new_tag"
            else
                # Third-party image, internal registry -> preserve original tag
                new_ref="$REGISTRY_URL/$short:$original_tag"
                info "$svc: third-party image — mirroring with its original tag ($original_tag) to internal registry, not '$new_tag'."
            fi
            docker tag "$source_ref" "$new_ref"
            info "Pushing $new_ref ..."
            docker push "$new_ref" && success "$svc -> $new_ref" || failed+=("$svc:$t")
        done
    done < <(get_services)
    [[ ${#skipped_hub[@]} -gt 0 ]] && info "Skipped Hub push for third-party images (not ours to publish): ${skipped_hub[*]}"

    COMPOSE_FILE="$saved_compose"; PROJECT_DIR="$saved_dir"

    echo ""
    if [[ ${#failed[@]} -eq 0 ]]; then
        record_deployed_version "$new_tag" "promoted from dev"
        success "Promoted as '$new_tag' and recorded for $target_env."
        if confirm "Deploy '$new_tag' to $target_env now?"; then
            discover_compose_file
            warn_if_hardcoded_tags
            local up_flags=(-d)
            [[ -n "$DEPLOY_SERVICES" ]] && up_flags+=(--no-deps)
            TAG="$new_tag" dc --env-file "$ENV_FILE" up "${up_flags[@]}" $DEPLOY_SERVICES \
                && { record_deployed_version "$new_tag" "deploy-after-promote"; success "Deployed $new_tag to $target_env."; } \
                || error "Deploy failed after promote — image is pushed, deploy manually when ready."
        fi
    else
        error "Some pushes failed (${failed[*]}) — NOT recording this as promoted. Fix and retry."
    fi
    ENVIRONMENT="$saved_env"
    [[ "$ENVIRONMENT" != "$target_env" ]] && discover_compose_file
}

# Picks from ACTUAL recorded history (not a guess) and redeploys that
# exact tag — no rebuild, just pull + recreate with the older version.
rollback_deployment() {
    require_project
    local hist; hist=$(version_history_file)
    [[ -f "$hist" ]] || { warn "No deployment history yet for this project."; return; }

    local all_entries=()
    while IFS=$'\t' read -r ts env tag note; do
        [[ "$env" == "$ENVIRONMENT" ]] && all_entries+=("$ts | $tag | $note")
    done < "$hist"
    [[ ${#all_entries[@]} -eq 0 ]] && { warn "No history for $ENVIRONMENT yet."; return; }

    echo "Recent deployments to $ENVIRONMENT (most recent first):"
    echo ""
    local shown=() idx=1 count=0
    for (( i=${#all_entries[@]}-1; i>=0 && count<10; i--, count++ )); do
        echo "  $idx. ${all_entries[$i]}"
        shown+=("${all_entries[$i]}")
        idx=$((idx+1))
    done

    read -rp "Roll back to which number: " num
    if ! [[ "$num" =~ ^[0-9]+$ ]] || (( num < 1 || num > ${#shown[@]} )); then
        error "Invalid selection."; return 1
    fi
    local target_tag; target_tag=$(echo "${shown[$((num-1))]}" | awk -F' \\| ' '{print $2}')

    confirm "Roll back $ENVIRONMENT to '$target_tag'? This redeploys that exact version now." || return
    warn_if_hardcoded_tags
    docker_login_check
    local up_flags=(-d --force-recreate)
    if [[ -n "$DEPLOY_SERVICES" ]]; then
        up_flags+=(--no-deps)
    else
        up_flags+=(--remove-orphans)
    fi
    TAG="$target_tag" dc --env-file "$ENV_FILE" pull $DEPLOY_SERVICES \
        && TAG="$target_tag" dc --env-file "$ENV_FILE" up "${up_flags[@]}" $DEPLOY_SERVICES \
        && { record_deployed_version "$target_tag" "rollback"; success "Rolled back $ENVIRONMENT to $target_tag."; } \
        || error "Rollback failed."
}

# Ground truth: reads the ACTUAL image tag of the RUNNING container,
# not what .env/compose say should be running — catches drift (e.g.
# .env changed but nothing redeployed yet).
show_deployed_versions() {
    require_project
    echo "CURRENTLY RUNNING VERSIONS ($ENVIRONMENT) — read from running containers"
    echo "--------------------------------------------------------"
    printf "%-20s %s\n" "SERVICE" "RUNNING IMAGE"
    echo "--------------------------------------------------------"
    while IFS= read -r s; do
        [[ -z "$s" ]] && continue
        local name; name=$(get_container_name "$s")
        if [[ -z "$name" ]] || ! docker ps --format '{{.Names}}' | grep -qx "$name"; then
            printf "%-20s %s\n" "$s" "not running"
            continue
        fi
        local img; img=$(docker inspect -f '{{.Config.Image}}' "$name" 2>/dev/null)
        printf "%-20s %s\n" "$s" "$img"
    done < <(get_services)
}

show_version_history() {
    require_project
    local hist; hist=$(version_history_file)
    [[ -f "$hist" ]] || { warn "No history yet for this project."; return; }
    echo "DEPLOYMENT HISTORY — $hist"
    echo "--------------------------------------------------------"
    printf "%-20s %-8s %-15s %s\n" "TIMESTAMP" "ENV" "TAG" "NOTE"
    echo "--------------------------------------------------------"
    while IFS=$'\t' read -r ts env tag note; do
        printf "%-20s %-8s %-15s %s\n" "$ts" "$env" "$tag" "$note"
    done < "$hist"
}

menu_release() {
    while true; do
        banner
        echo "RELEASE MANAGEMENT"
        echo "--------------------------------------"
        echo "This is how you avoid the 'latest' trap: every deploy gets a real"
        echo "version number and is recorded, so you always know what's running"
        echo "and can go back to exactly what worked before."
        echo "  1 = ship a tested dev build as a real numbered release."
        echo "  2 = go back to any previously recorded version, on demand."
        echo "  3 = ground truth: what's ACTUALLY running right now."
        echo "  4 = full history of every deploy/promote/rollback recorded."
        echo "--------------------------------------"
        echo "1. Promote Build to Production"
        echo "2. Rollback to Previous Version"
        echo "3. Show Deployed Versions (ground truth)"
        echo "4. Show Version History"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) promote_to_production ;;
            2) rollback_deployment ;;
            3) show_deployed_versions ;;
            4) show_version_history ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

push_images() {
    require_project
    # VERSION here retags the source image under the target registry
    # with a specific tag before pushing. Blank input means "keep the
    # tag already in the source image reference" — for the common case
    # where you built with a tag and just want to ship that same tag.
    read -rp "Retag with version [blank = keep source tag]: " VERSION

    local targets=(); while IFS= read -r t; do targets+=("$t"); done < <(resolve_push_targets)
    info "Push target(s): ${targets[*]}"

    local usable_targets=()
    for t in "${targets[@]}"; do
        if registry_login "$t"; then
            usable_targets+=("$t")
        else
            warn "$t not usable (login failed / not configured) — skipping it, continuing with the rest."
        fi
    done
    [[ ${#usable_targets[@]} -eq 0 ]] && { error "No usable push target — nothing to do."; return 1; }

    local failed=()
    local skipped_hub=()
    while IFS= read -r svc || [[ -n "$svc" ]]; do
        [[ -z "$svc" ]] && continue
        local source_ref; source_ref=$(get_service_image "$svc")
        [[ -z "$source_ref" ]] && { warn "$svc has no image reference — skipped."; continue; }
        if ! docker image inspect "$source_ref" >/dev/null 2>&1; then
            warn "$svc: $source_ref not present locally — build or pull it first. Skipped."
            failed+=("$svc:not-local")
            continue
        fi

        # Parse ref into repo (no tag) and short name (no registry/user).
        # Use single % (non-greedy from end) so a registry with a port
        # like "10.0.0.1:5000/user/app:v1" strips only the trailing tag.
        local repo="${source_ref%:*}"
        local source_tag="${source_ref##*:}"
        # If there was no ':' in the source, source_tag equals source_ref;
        # in that case treat tag as "latest".
        [[ "$source_tag" == "$source_ref" ]] && source_tag="latest"
        local short="${repo##*/}"
        local push_tag="${VERSION:-$source_tag}"

        # Own-image test: only images we actually build locally are ours
        # to publish to Docker Hub. Third-party pulled images (postgres,
        # minio, redis, etc.) still go to the internal registry — that
        # IS the point of an airgap cache — but we never push them to
        # Hub under our namespace, which would just clutter it.
        local is_ours=0
        service_is_built_locally "$svc" && is_ours=1

        for t in "${usable_targets[@]}"; do
            if [[ "$t" == "hub" && $is_ours -eq 0 ]]; then
                skipped_hub+=("$svc")
                continue
            fi
            local target_ref
            if [[ "$t" == "hub" ]]; then
                target_ref="$DOCKER_USERNAME/$short:$push_tag"
            else
                target_ref="$REGISTRY_URL/$short:$push_tag"
            fi
            if ! docker tag "$source_ref" "$target_ref"; then
                error "$svc: retag failed ($source_ref -> $target_ref)"
                failed+=("$svc:$t")
                continue
            fi
            info "Pushing $target_ref ..."
            docker push "$target_ref" && success "$svc -> $target_ref" || failed+=("$svc:$t")
        done
    done < <(get_services)
    echo ""
    [[ ${#skipped_hub[@]} -gt 0 ]] && info "Skipped Hub push for third-party images (not ours to publish): ${skipped_hub[*]}"
    [[ ${#failed[@]} -eq 0 ]] && success "All eligible images pushed to: ${usable_targets[*]}" || error "Failed: ${failed[*]}"
}

pull_images() {
    require_project
    docker_login_check
    dc pull
}

# ONE COMMAND for the Docker-Hub -> internal-registry migration:
# for every discovered service, pull its CURRENT image (from wherever
# it's configured today, e.g. Docker Hub), retag it under the new
# registry, and push it there. Run this while old-registry access
# still works — it's the bridge between "before" and "after".
# DIRECT sync: pull from Hub, push to internal registry — for a host
# that can reach BOTH right now (no SFTP/bundle needed). This is the
# tool for "pull from hub and push to registry" as an ongoing, repeatable
# action, not just a one-time cutover event. Uses the SAME saved
# credentials as everything else (registry_login), so it only asks
# once per server, same as Push/Pull.
sync_hub_to_registry() {
    require_project
    local target_registry="${REGISTRY_URL:-}"
    if [[ -z "$target_registry" ]]; then
        read -rp "Internal registry URL (e.g. 10.204.30.X:5000): " target_registry
        [[ -z "$target_registry" ]] && { error "Registry URL required."; return 1; }
    else
        info "Using saved internal registry: $target_registry (Setup > Configure Registry Credentials to change it)"
    fi

    info "This host needs to reach BOTH Docker Hub AND $target_registry for this to work."
    info "For each service: pull the current Hub image, retag it, push to $target_registry."
    confirm "Proceed?" || return

    registry_login hub      || { error "Hub login failed — cannot pull."; return 1; }
    registry_login internal || { error "Internal registry login failed — cannot push."; return 1; }

    local failed=()
    while IFS= read -r svc || [[ -n "$svc" ]]; do
        [[ -z "$svc" ]] && continue
        local old_ref; old_ref=$(get_service_image "$svc")
        [[ -z "$old_ref" ]] && { warn "$svc has no image reference — skipped."; continue; }
        local short_name="${old_ref##*/}"
        local new_ref="${target_registry}/${short_name}"

        info "Pulling $old_ref ..."
        if ! docker pull "$old_ref" 2>/dev/null && ! docker image inspect "$old_ref" >/dev/null 2>&1; then
            error "$old_ref not available locally or remotely — skipped."
            failed+=("$svc")
            continue
        fi

        docker tag "$old_ref" "$new_ref"
        info "Pushing $new_ref ..."
        docker push "$new_ref" && success "$svc synced -> $new_ref" || { error "$svc push failed."; failed+=("$svc"); }
    done < <(get_services)

    echo ""
    [[ ${#failed[@]} -eq 0 ]] && success "All services synced to $target_registry." || error "Failed: ${failed[*]}"

    if [[ -z "${REGISTRY_URL:-}" ]]; then
        echo ""
        warn "This registry isn't saved yet — run Setup > Configure Registry Credentials"
        warn "so future Push/Pull/Sync commands use it automatically."
    fi
}

# Read-only view of current registry config — no prompts, just shows
# what's configured, since Configure Registry Credentials always asks.
registry_status() {
    echo "REGISTRY STATUS"
    echo "--------------------------------------------------------"
    printf "%-22s: %s\n" "Push Target" "${PUSH_TARGET:-both (default)}"
    printf "%-22s: %s\n" "Docker Hub username" "${DOCKER_USERNAME:-<not set>}"
    printf "%-22s: %s\n" "Docker Hub password" "$([[ -n "${DOCKER_PASSWORD:-}" ]] && echo 'saved' || echo '<not set>')"
    printf "%-22s: %s\n" "Internal registry URL" "${REGISTRY_URL:-<not set>}"
    printf "%-22s: %s\n" "Internal registry user" "${REGISTRY_USERNAME:-<not set>}"
    printf "%-22s: %s\n" "Internal registry pass" "$([[ -n "${REGISTRY_PASSWORD:-}" ]] && echo 'saved' || echo '<not set>')"
}

# Quick reachability + auth check for the internal registry, without
# needing its (optional) web UI — hits the registry's own catalog API.
test_registry_connectivity() {
    local target="${REGISTRY_URL:-}"
    [[ -z "$target" ]] && read -rp "Internal registry URL to test: " target
    [[ -z "$target" ]] && { error "Registry URL required."; return 1; }

    local auth_args=()
    [[ -n "${REGISTRY_USERNAME:-}" ]] && auth_args=(-u "${REGISTRY_USERNAME}:${REGISTRY_PASSWORD:-}")

    # Try HTTPS first (the real deployment case), then HTTP (labs and
    # LAN registries running without TLS). Old code hardcoded http://
    # which failed against any properly-set-up registry.
    local scheme_used="" response="" code="" body=""
    for scheme in https http; do
        info "Checking ${scheme}://${target}/v2/_catalog ..."
        response=$(curl -sk --max-time 5 -w "\n%{http_code}" "${auth_args[@]}" "${scheme}://${target}/v2/_catalog" 2>/dev/null)
        code="${response##*$'\n'}"
        body="${response%$'\n'*}"
        if [[ "$code" != "000" ]]; then
            scheme_used="$scheme"
            break
        fi
    done

    case "$code" in
        200) success "Reachable via $scheme_used and authenticated. Repositories:"; echo "$body" ;;
        401) warn "Reachable via $scheme_used, but authentication failed — check Registry username/password." ;;
        000) error "Could not reach $target on either HTTPS or HTTP — check network path / firewall (see Setup > Connectivity Check)." ;;
        *)   warn "Unexpected response via $scheme_used (HTTP $code): $body" ;;
    esac
}

menu_registry() {
    while true; do
        banner
        echo "REGISTRY ($ENVIRONMENT) — push target: ${PUSH_TARGET:-both}"
        echo "--------------------------------------"
        echo "Push/Pull use whatever Push Target is configured in Setup >"
        echo "Configure Registry Credentials (hub / internal / both)."
        echo ""
        echo "Own-images vs third-party: 'Push Images' and 'Promote' only push"
        echo "to Docker Hub images that HAVE a build: section in your compose"
        echo "file (i.e. images YOU build). Third-party images like postgres,"
        echo "minio, redis are always skipped from Hub push — but still get"
        echo "pushed to the internal registry when it's a target, so an airgap"
        echo "host has a full local cache of everything it needs."
        echo ""
        echo "Moving images from Hub to your internal registry — two paths:"
        echo "  - This host can reach BOTH Hub and the registry right now:"
        echo "      use 'Sync: Pull from Hub, Push to Registry' (3)."
        echo "  - This host is offline/air-gapped from one of them:"
        echo "      Image Management > Save ALL Images (creates a bundle) ->"
        echo "      SFTP it over -> 'Import Bundle & Push to Registry' (4) here."
        echo "--------------------------------------"
        echo "1. Push Images"
        echo "2. Pull Images"
        echo "3. Sync: Pull from Hub, Push to Registry (needs both reachable)"
        echo "4. Import Bundle & Push to Registry (after SFTP transfer)"
        echo "5. Registry Status (show current config)"
        echo "6. Test Registry Connectivity"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) push_images ;;
            2) pull_images ;;
            3) sync_hub_to_registry ;;
            4) bundle_to_registry ;;
            5) registry_status ;;
            6) test_registry_connectivity ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

###########################################################
# ENVIRONMENT FILE MANAGEMENT
###########################################################

env_status() {
    require_project
    if [[ ! -f "$ENV_FILE" ]]; then
        error "$ENV_FILE does not exist."
        confirm "Create an empty $ENV_FILE now?" && touch "$ENV_FILE" && success "Created $ENV_FILE"
        return
    fi
    info "Keys currently set in $ENV_FILE:"; echo ""
    grep -Ev '^\s*(#|$)' "$ENV_FILE" | cut -d= -f1 | while read -r key; do
        echo -e "  ${C_GREEN}SET${C_RESET}  $key"
    done
}

env_show_all() {
    require_project
    [[ -f "$ENV_FILE" ]] || { error "$ENV_FILE does not exist."; return; }
    info "All keys in $ENV_FILE (sensitive values masked):"; echo ""
    while IFS='=' read -r key value; do
        [[ -z "$key" || "$key" == \#* ]] && continue
        if [[ "$key" =~ (PASSWORD|SECRET|KEY)$ ]]; then
            [[ -n "$value" ]] && printf "  %-25s %s****(masked)\n" "$key" "${value:0:2}" || printf "  %-25s (empty)\n" "$key"
        else
            printf "  %-25s %s\n" "$key" "${value:-<empty>}"
        fi
    done < "$ENV_FILE"
}

env_edit() {
    require_project
    [[ -f "$ENV_FILE" ]] || { warn "$ENV_FILE does not exist yet."; touch "$ENV_FILE"; }
    "${EDITOR:-nano}" "$ENV_FILE"
}

menu_env() {
    while true; do
        banner
        echo "ENVIRONMENT FILE ($ENV_FILE)"
        echo "--------------------------------------"
        echo "This is the .env for the CURRENTLY ACTIVE environment ($ENVIRONMENT)"
        echo "shown above — switch environments in Setup if you meant the other one."
        echo "  1 = which keys exist / are empty (no values shown)."
        echo "  2 = actual values (passwords/secrets masked)."
        echo "  3 = open it in an editor to make changes."
        echo "--------------------------------------"
        echo "1. Env Status (list keys)"
        echo "2. Env Show All (values, secrets masked)"
        echo "3. Env Edit"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) env_status ;;
            2) env_show_all ;;
            3) env_edit ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

###########################################################
# DEPLOYMENT
###########################################################

deploy() {
    require_project
    [[ -f "$ENV_FILE" ]] || { error "$ENV_FILE missing."; return 1; }
    warn_if_hardcoded_tags
    get_version_for_deploy || return 1
    docker_login_check
    local scope_display="${DEPLOY_SERVICES:-<all>}"
    # --no-deps when scoped: if a service in the compose has depends_on
    # pointing at another service, and that other service runs on a
    # different host in this deployment, we don't want Compose to try
    # starting a local copy of it here just because of the depends_on
    # relationship. --no-deps tells Compose to only touch the services
    # we explicitly named. When scope is empty (host runs everything),
    # we omit --no-deps so normal dependency ordering still works.
    local up_flags=(-d)
    [[ -n "$DEPLOY_SERVICES" ]] && up_flags+=(--no-deps)
    info "Deploying $ENVIRONMENT (tag: $VERSION, services: $scope_display)..."
    if TAG="$VERSION" dc --env-file "$ENV_FILE" up "${up_flags[@]}" $DEPLOY_SERVICES; then
        record_deployed_version "$VERSION" "deploy[$scope_display]"
        success "Deployment triggered (tag: $VERSION, services: $scope_display)."
    else
        error "Deploy failed."
    fi
}

stop_app() {
    require_project
    if [[ -n "$DEPLOY_SERVICES" ]]; then
        # Scoped host: don't run `dc down` (that operates on the whole
        # compose project, which would try to remove networks that
        # other hosts sharing this compose file are still using).
        # Stop + remove only this host's services instead.
        confirm "Stop and remove containers for [$DEPLOY_SERVICES]? (services running on other hosts are unaffected)" || return
        dc stop $DEPLOY_SERVICES && dc rm -f $DEPLOY_SERVICES
    else
        confirm "Stop and remove all $ENVIRONMENT containers on this host?" || return
        dc down
    fi
}

restart_app() {
    require_project
    dc restart $DEPLOY_SERVICES
}

restart_one() {
    require_project
    local svc; svc=$(select_service)
    [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
    dc restart "$svc"
}

redeploy_all() {
    require_project
    [[ -f "$ENV_FILE" ]] || { error "$ENV_FILE missing."; return 1; }
    warn_if_hardcoded_tags
    docker_login_check
    get_version_for_deploy || return 1
    local scope_display="${DEPLOY_SERVICES:-<all>}"
    TAG="$VERSION" dc --env-file "$ENV_FILE" pull $DEPLOY_SERVICES
    # --remove-orphans and --no-deps serve opposite purposes:
    #   scoped   -> --no-deps (don't touch services running elsewhere)
    #   unscoped -> --remove-orphans (clean up truly orphaned containers)
    local up_args=(--force-recreate)
    if [[ -n "$DEPLOY_SERVICES" ]]; then
        up_args+=(--no-deps)
    else
        up_args+=(--remove-orphans)
    fi
    if TAG="$VERSION" dc --env-file "$ENV_FILE" up -d "${up_args[@]}" $DEPLOY_SERVICES; then
        record_deployed_version "$VERSION" "redeploy-all[$scope_display]"
        success "Redeploy complete (tag: $VERSION, services: $scope_display)."
    else
        error "Redeploy failed."
    fi
}

redeploy_one() {
    require_project
    [[ -f "$ENV_FILE" ]] || { error "$ENV_FILE missing."; return 1; }
    warn_if_hardcoded_tags
    docker_login_check
    local svc; svc=$(select_service)
    [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
    get_version_for_deploy || return 1
    TAG="$VERSION" dc --env-file "$ENV_FILE" pull "$svc"
    # --no-deps always for single-service redeploy: we're explicitly
    # touching one service, don't drag its depends_on chain along.
    if TAG="$VERSION" dc --env-file "$ENV_FILE" up -d --force-recreate --no-deps "$svc"; then
        record_deployed_version "$VERSION" "redeploy-$svc"
        success "$svc redeployed (tag: $VERSION)."
    else
        error "$svc redeploy failed."
    fi
}

health_check() {
    require_project
    info "Container status ($ENVIRONMENT):"; echo ""
    dc ps
    echo ""
    local bad; bad=$(dc ps --format '{{.Name}} {{.Status}}' 2>/dev/null | grep -viE 'up|running' || true)
    [[ -n "$bad" ]] && { warn "Not healthy/running:"; echo "$bad"; } || success "All containers appear up."
}

shell_into_container() {
    require_project
    local svc; svc=$(select_service)
    [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
    local name; name=$(get_container_name "$svc")
    [[ -z "$name" ]] && { error "No container found for $svc."; return 1; }
    if ! docker ps --format '{{.Names}}' | grep -qx "$name"; then
        error "Container '$name' is not running."; return 1
    fi
    info "Opening shell in $name (type 'exit' to leave)..."
    docker exec -it "$name" sh -c "command -v bash >/dev/null 2>&1 && exec bash || exec sh"
}

# Generic replacement for the old hardcoded "nginx_test" — works against
# whichever service the user picks, detecting `nginx -t` if present.
test_container_config() {
    require_project
    local svc; svc=$(select_service)
    [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
    local name; name=$(get_container_name "$svc")
    [[ -z "$name" ]] && { error "No container found for $svc."; return 1; }
    if docker exec "$name" sh -c 'command -v nginx' >/dev/null 2>&1; then
        info "Testing nginx config inside $name ..."
        docker exec "$name" nginx -t
    else
        warn "No 'nginx' binary found in $name — nothing to validate here."
    fi
}

container_inspect() {
    require_project
    local svc; svc=$(select_service)
    [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
    local name; name=$(get_container_name "$svc")
    [[ -z "$name" ]] && { error "No container found for $svc."; return 1; }

    local image status health restarts ip ports volumes networks policy
    image=$(docker inspect -f '{{.Config.Image}}' "$name" 2>/dev/null)
    status=$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null)
    health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}' "$name" 2>/dev/null)
    restarts=$(docker inspect -f '{{.RestartCount}}' "$name" 2>/dev/null)
    ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$name" 2>/dev/null)
    ports=$(docker inspect -f '{{range $p,$c := .NetworkSettings.Ports}}{{$p}} {{end}}' "$name" 2>/dev/null)
    volumes=$(docker inspect -f '{{range .Mounts}}{{.Source}} -> {{.Destination}}{{println}}{{end}}' "$name" 2>/dev/null)
    networks=$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$name" 2>/dev/null)
    policy=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$name" 2>/dev/null)

    echo "CONTAINER INSPECT"; echo "--------------------------------------------------------"; echo ""
    printf "%-16s: %s\n" "Container" "$name"
    printf "%-16s: %s\n" "Image" "$image"
    printf "%-16s: %s\n" "Status" "$status"
    printf "%-16s: %s\n" "Health" "${health:--}"
    printf "%-16s: %s\n" "Restart Count" "$restarts"
    printf "%-16s: %s\n" "Restart Policy" "${policy:--}"
    printf "%-16s: %s\n" "IP Address" "${ip:-N/A}"
    echo ""; echo "Ports:"; [[ -n "$ports" ]] && echo "$ports" || echo "  (none)"
    echo ""; echo "Volumes:"; [[ -n "$volumes" ]] && echo "$volumes" || echo "  (none)"
    echo "Networks:"; echo "  $networks"
}

menu_deploy() {
    while true; do
        banner
        echo "DEPLOYMENT ($ENVIRONMENT) — scope on this host: ${DEPLOY_SERVICES:-<all services>}"
        echo "--------------------------------------"
        echo "Deploy      = start containers using whatever image is already"
        echo "              pulled/built locally (fast, no network needed)."
        echo "Redeploy    = PULLS the latest image first, then recreates the"
        echo "              container (use this after pushing a new version)."
        echo "Restart     = just restarts the existing container, same image,"
        echo "              same code — use for config/env changes, not new code."
        echo ""
        echo "Login for pull happens automatically — the script logs into each"
        echo "distinct registry that any service's image: line actually points at,"
        echo "so a compose file mixing Hub + internal images just works."
        echo ""
        echo "Scope: when this host is scoped to a subset of services, only"
        echo "those are touched by 1/3/5 — services running on other hosts"
        echo "are unaffected. To change scope: Setup > Configure Deploy Scope."
        echo "--------------------------------------"
        echo " 1. Deploy"
        echo " 2. Stop"
        echo " 3. Restart All"
        echo " 4. Restart Single Service"
        echo " 5. Redeploy All (pull + recreate)"
        echo " 6. Redeploy One Service"
        echo " 7. Health Check / Status"
        echo " 8. Shell Into a Container"
        echo " 9. Test Container Config (auto-detects nginx)"
        echo "10. Inspect Container"
        echo " 0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) deploy ;;
            2) stop_app ;;
            3) restart_app ;;
            4) restart_one ;;
            5) redeploy_all ;;
            6) redeploy_one ;;
            7) health_check ;;
            8) shell_into_container ;;
            9) test_container_config ;;
            10) container_inspect ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

###########################################################
# LOGS
###########################################################

logs_all() { require_project; dc logs -f || true; }

logs_one() {
    require_project
    local svc; svc=$(select_service)
    [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
    dc logs -f "$svc" || true
}

logs_dump_all() {
    require_project
    local ts out; ts=$(date +%Y%m%d_%H%M%S); out="$LOG_DIR/${ENVIRONMENT}_all_${ts}.log"
    dc logs --no-color --timestamps > "$out"
    success "Saved: $out"
}

logs_dump_one() {
    require_project
    local svc; svc=$(select_service)
    [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
    local ts out; ts=$(date +%Y%m%d_%H%M%S); out="$LOG_DIR/${ENVIRONMENT}_${svc}_${ts}.log"
    dc logs --no-color --timestamps "$svc" > "$out"
    success "Saved: $out"
}

menu_logs() {
    while true; do
        banner
        echo "LOGS ($ENVIRONMENT)"
        echo "--------------------------------------"
        echo "Live  = streams in real time, Ctrl+C to stop watching (nothing saved)."
        echo "Dump  = one-shot snapshot saved to a file in $LOG_DIR"
        echo "        — use this to share logs or search through past output."
        echo "--------------------------------------"
        echo "1. Live Logs (all services)"
        echo "2. Live Logs (single service)"
        echo "3. Dump Logs to File (all services)"
        echo "4. Dump Logs to File (single service)"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) logs_all ;;
            2) logs_one ;;
            3) logs_dump_all ;;
            4) logs_dump_one ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

###########################################################
# IMAGE MANAGEMENT
###########################################################

list_images() { docker images; }

save_image_single() {
    require_project
    local svc; svc=$(select_service)
    [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
    local ref; ref=$(get_service_image "$svc")
    [[ -z "$ref" ]] && { error "No image configured for $svc."; return 1; }
    if ! docker image inspect "$ref" >/dev/null 2>&1; then
        error "$ref not present locally — build or pull it first."
        return 1
    fi
    local out="$IMAGE_DIR/${ref//[:\/]/_}.tar.gz"
    info "Saving $ref -> $out"
    info "(no progress bar for this step — can take a minute or two for large images, it is still running)"
    if docker save "$ref" | gzip > "$out"; then
        success "Saved: $out"
    else
        error "Save failed."
        rm -f "$out"
        return 1
    fi
}

save_all_images() {
    require_project
    local ts bundle_dir; ts=$(date +%Y%m%d_%H%M%S); bundle_dir="$IMAGE_DIR/bundle_${ts}"
    mkdir -p "$bundle_dir"
    : > "$bundle_dir/manifest.tsv"   # svc<TAB>original_image_ref — read by bundle_to_registry on the other end

    local saved=0
    local skipped=()   # Explicit list of services that didn't make it in
    # `|| [[ -n "$svc" ]]` is the guard for the classic bash bug where
    # `while read` returns non-zero on EOF-without-newline and drops
    # the last entry. Applied to every read loop in the transfer path.
    while IFS= read -r svc || [[ -n "$svc" ]]; do
        [[ -z "$svc" ]] && continue
        local ref; ref=$(get_service_image "$svc")
        if [[ -z "$ref" ]]; then
            warn "$svc: no image reference (no image: field, and no auto-built image found) — skipped."
            skipped+=("$svc:no-image-ref")
            continue
        fi
        local out_file="$bundle_dir/${ref//[:\/]/_}.tar.gz"
        if docker image inspect "$ref" >/dev/null 2>&1; then
            info "Saving $ref (no progress bar — please wait, this can take a while)..."
            if docker save "$ref" | gzip > "$out_file"; then
                # Sanity-check the file is non-empty before recording it
                # as saved. `gzip` on an empty stream produces a valid
                # but useless ~20-byte file, and docker load on it fails
                # silently on the other side. Better to catch it here.
                if [[ -s "$out_file" ]] && [[ $(stat -c%s "$out_file" 2>/dev/null || echo 0) -gt 100 ]]; then
                    printf "%s\t%s\n" "$svc" "$ref" >> "$bundle_dir/manifest.tsv"
                    saved=$((saved + 1))
                else
                    warn "$svc: save produced a suspiciously small file for $ref — treating as failed."
                    rm -f "$out_file"
                    skipped+=("$svc:empty-save")
                fi
            else
                warn "$svc: docker save failed for $ref."
                # Remove the partial/empty file so it doesn't get bundled
                # and confuse the receiving side.
                rm -f "$out_file"
                skipped+=("$svc:save-failed")
            fi
        else
            local available; available=$(list_local_tags_for_repo "$ref")
            warn "$ref not found locally — skipped."
            if [[ -n "$available" ]]; then
                warn "  But these tags DO exist locally for this repo (tag mismatch — did the compose file's image: field drift from what was actually built/pulled?):"
                echo "$available" | sed 's/^/    /'
                skipped+=("$svc:tag-mismatch")
            else
                warn "  No tags at all found locally for this repo — never built/pulled on this host."
                skipped+=("$svc:not-present")
            fi
        fi
    done < <(get_services)

    if [[ $saved -eq 0 ]]; then
        error "0 images actually saved — refusing to create an empty bundle."
        error "Are the images built (Build menu) or pulled (Registry > Pull) locally first?"
        rm -rf "$bundle_dir"
        return 1
    fi

    info "Compressing final bundle (please wait, no progress bar for this step)..."
    tar -czf "${bundle_dir}.tar.gz" -C "$IMAGE_DIR" "$(basename "$bundle_dir")"
    rm -rf "$bundle_dir"
    success "Bundled: ${bundle_dir}.tar.gz ($saved image(s))"
    info "Contents:"
    tar -tzf "${bundle_dir}.tar.gz"   # so you can visually confirm it's not empty

    # Explicit skipped-summary before SFTP so problems are caught HERE,
    # not on the receiving side after a big file transfer.
    if [[ ${#skipped[@]} -gt 0 ]]; then
        echo ""
        warn "WARNING: ${#skipped[@]} service(s) were NOT included in the bundle:"
        for s in "${skipped[@]}"; do warn "  - $s"; done
        warn "Investigate before transferring — the receiving host will be missing these."
        warn "Common cause: image built with one tag but compose file's image: field says another."
        warn "Fix: either build with 'TAG=x docker compose build' matching your image: line, or pull first."
    fi

    info "SFTP this single file to the private-network server, then use"
    info "Registry > Push a Transfer Bundle to Internal Registry there — nothing else is manual."
}

# Counterpart to save_all_images, run on the PRIVATE-NETWORK side after
# the bundle has been SFTP'd over. Loads every image in the bundle and
# pushes each to the internal registry, using the manifest to know the
# exact original ref (so retagging is exact, not filename-guessed).
# This is the "only manual step is the SFTP transfer" requirement —
# everything else here is one command.
bundle_to_registry() {
    ls "$IMAGE_DIR"/bundle_*.tar.gz 2>/dev/null || { warn "No bundle files found in $IMAGE_DIR — SFTP one there first."; return; }
    echo ""
    read -rp "Bundle filename: " BUNDLE
    local full="$IMAGE_DIR/$BUNDLE"
    [[ -f "$full" ]] || { error "Not found: $full"; return 1; }

    read -rp "Internal registry URL [${REGISTRY_URL:-none set}]: " input_url
    local target_registry="${input_url:-$REGISTRY_URL}"
    [[ -z "$target_registry" ]] && { error "Registry URL required."; return 1; }

    # Integrity check FIRST — a truncated SFTP transfer produces a
    # tar that half-extracts and then confuses everything downstream
    # with a "manifest missing" error. Better to fail here with the
    # actual reason.
    info "Verifying bundle integrity..."
    if ! tar -tzf "$full" >/dev/null 2>&1; then
        error "Bundle is corrupt or truncated: $full"
        error "Re-transfer it via SFTP and try again (check the file size on both sides)."
        return 1
    fi

    local tmp; tmp=$(mktemp -d)
    info "Extracting bundle (please wait, no progress bar for this step)..."
    tar -xzf "$full" -C "$tmp"
    local extracted_dir; extracted_dir=$(find "$tmp" -maxdepth 1 -type d -name 'bundle_*' | head -n1)
    [[ -z "$extracted_dir" ]] && extracted_dir="$tmp"

    # Quick sanity check that the bundle has content at all — the
    # per-manifest verification below is the authoritative check, but
    # this catches "totally empty bundle" fast.
    if ! find "$extracted_dir" -name '*.tar.gz' -print -quit | grep -q .; then
        error "No .tar.gz image files found inside $BUNDLE — is this a valid bundle from Save ALL Images?"
        rm -rf "$tmp"
        return 1
    fi

    if [[ ! -f "$extracted_dir/manifest.tsv" ]]; then
        error "No manifest.tsv in bundle — cannot retag reliably. Images were loaded but not pushed; retag manually."
        rm -rf "$tmp"
        return 1
    fi

    # Cross-check manifest against actually-extracted tar files BEFORE
    # trying to load anything. Catches bundles that were half-built on
    # the sending side (a service silently skipped over there would
    # show up here as a manifest entry with no matching .tar.gz).
    local manifest_count=0
    local missing_from_bundle=()
    while IFS=$'\t' read -r svc orig_ref || [[ -n "$svc" ]]; do
        [[ -z "$svc" ]] && continue
        manifest_count=$((manifest_count + 1))
        local expected="${extracted_dir}/${orig_ref//[:\/]/_}.tar.gz"
        [[ -f "$expected" ]] || missing_from_bundle+=("$svc ($orig_ref)")
    done < "$extracted_dir/manifest.tsv"

    if [[ ${#missing_from_bundle[@]} -gt 0 ]]; then
        warn "The manifest lists services whose .tar.gz is missing from the bundle:"
        for m in "${missing_from_bundle[@]}"; do warn "  - $m"; done
        warn "These were skipped on the SENDING side — fix save_all_images output there and re-transfer."
    fi

    # Explicit non-interactive-friendly login against the target registry
    # (using it exactly as typed above, which may differ from the saved
    # REGISTRY_URL if this bundle is going to a different registry):
    if [[ -n "${REGISTRY_USERNAME:-}" && -n "${REGISTRY_PASSWORD:-}" ]]; then
        echo "$REGISTRY_PASSWORD" | docker login "$target_registry" -u "$REGISTRY_USERNAME" --password-stdin \
            || { error "Login to $target_registry failed."; rm -rf "$tmp"; return 1; }
    else
        docker login "$target_registry"
    fi

    # Load ONLY the tar files referenced by the manifest, in manifest
    # order — not every *.tar.gz find happens to see. This prevents
    # a stray leftover file in the bundle dir from being loaded, and
    # (more importantly) lets us report accurately per-service whether
    # its specific image made it in.
    local loaded_refs=()      # image refs that docker load reported as loaded
    local load_failed=()      # services whose specific tar failed to load
    while IFS=$'\t' read -r svc orig_ref || [[ -n "$svc" ]]; do
        [[ -z "$svc" ]] && continue
        local tar_file="${extracted_dir}/${orig_ref//[:\/]/_}.tar.gz"
        [[ -f "$tar_file" ]] || continue   # already flagged above
        info "Loading $(basename "$tar_file") ($svc -> $orig_ref)"
        # Capture docker load's output so we can confirm THIS specific
        # ref actually loaded — not just "some" image loaded from this
        # tar. A corrupted tar can `docker load` a partial image that
        # gets tagged differently, silently, which then fails to tag
        # later with a confusing error. Better to check right here.
        local load_out
        if load_out=$(gunzip -c "$tar_file" | docker load 2>&1); then
            echo "$load_out" | sed 's/^/    /'
            if docker image inspect "$orig_ref" >/dev/null 2>&1; then
                loaded_refs+=("$orig_ref")
            else
                warn "$svc: tar loaded, but expected ref '$orig_ref' isn't present after load."
                warn "  This usually means the tar was built from a different-tagged image than the manifest recorded."
                load_failed+=("$svc")
            fi
        else
            warn "$svc: docker load failed for $(basename "$tar_file")"
            echo "$load_out" | sed 's/^/    /'
            load_failed+=("$svc")
        fi
    done < "$extracted_dir/manifest.tsv"

    if [[ ${#loaded_refs[@]} -eq 0 ]]; then
        error "0 images actually loaded from bundle — cannot proceed to tag/push."
        rm -rf "$tmp"
        return 1
    fi

    local failed=()
    while IFS=$'\t' read -r svc orig_ref || [[ -n "$svc" ]]; do
        [[ -z "$svc" ]] && continue
        # Skip services that didn't load — already reported above,
        # don't add a confusing second error for the same root cause.
        local was_loaded=0
        for r in "${loaded_refs[@]}"; do [[ "$r" == "$orig_ref" ]] && was_loaded=1; done
        [[ $was_loaded -eq 0 ]] && { failed+=("$svc:did-not-load"); continue; }

        local short="${orig_ref##*/}"
        local new_ref="${target_registry}/${short}"
        info "Tagging $orig_ref -> $new_ref"
        if ! docker tag "$orig_ref" "$new_ref"; then
            error "$svc: tag failed ($orig_ref -> $new_ref)"
            failed+=("$svc:tag-failed")
            continue
        fi
        info "Pushing $new_ref ..."
        docker push "$new_ref" && success "$svc -> $new_ref" || failed+=("$svc:push-failed")
    done < "$extracted_dir/manifest.tsv"

    rm -rf "$tmp"
    echo ""
    echo "Bundle summary:"
    echo "  Manifest entries:      $manifest_count"
    echo "  Missing from bundle:   ${#missing_from_bundle[@]}"
    echo "  Failed to load:        ${#load_failed[@]}"
    echo "  Successfully pushed:   $(( ${#loaded_refs[@]} - $(printf '%s\n' "${failed[@]}" | grep -c ':push-failed$' 2>/dev/null || echo 0) ))"
    echo ""
    [[ ${#failed[@]} -eq 0 ]] && success "All manifest images pushed to $target_registry." || error "Failed: ${failed[*]}"
}

load_image_single() {
    ls "$IMAGE_DIR"; echo ""
    read -rp "Tar file (.tar or .tar.gz) : " FILE
    local full="$IMAGE_DIR/$FILE"
    [[ -f "$full" ]] || { error "File not found: $full"; return 1; }
    info "Loading $FILE (please wait, this can take a moment)..."
    local ok=1
    if [[ "$FILE" == *.gz ]]; then
        gunzip -c "$full" | docker load || ok=0
    else
        docker load -i "$full" || ok=0
    fi
    [[ $ok -eq 1 ]] && success "Loaded $FILE" || error "Load failed for $FILE"
}

load_all_images() {
    ls "$IMAGE_DIR"/*.tar.gz 2>/dev/null || { warn "No bundles found."; return; }
    read -rp "Bundle filename : " BUNDLE
    local full="$IMAGE_DIR/$BUNDLE"
    [[ -f "$full" ]] || { error "Not found: $full"; return 1; }
    local tmp; tmp=$(mktemp -d)
    info "Extracting bundle (please wait, no progress bar for this step)..."
    tar -xzf "$full" -C "$tmp"

    local tar_files=()
    while IFS= read -r -d '' f; do tar_files+=("$f"); done \
        < <(find "$tmp" -name '*.tar.gz' -print0)

    if [[ ${#tar_files[@]} -eq 0 ]]; then
        error "No .tar.gz files found inside $BUNDLE — is this a valid bundle?"
        rm -rf "$tmp"
        return 1
    fi

    local loaded=0
    for f in "${tar_files[@]}"; do
        info "Loading $(basename "$f")"
        if gunzip -c "$f" | docker load; then
            loaded=$((loaded + 1))
        else
            warn "Failed to load $(basename "$f")"
        fi
    done
    rm -rf "$tmp"

    if [[ $loaded -eq 0 ]]; then
        error "0 images loaded — bundle may be corrupt."
        return 1
    fi
    success "Bundle loaded ($loaded image(s))."
}

remove_image() {
    docker images; echo ""
    read -rp "Image Name : " IMAGE
    read -rp "Tag : " TAG
    confirm "Remove $IMAGE:$TAG ?" && docker rmi "$IMAGE:$TAG"
}

menu_images() {
    while true; do
        banner
        echo "IMAGE MANAGEMENT"
        echo "--------------------------------------"
        echo "3 = the offline-transfer starting point: bundles every"
        echo "service's image + a manifest into ONE file to SFTP elsewhere."
        echo "After transferring it, use Registry > Import Bundle & Push"
        echo "to Registry (not here) to load it and push to the registry."
        echo "--------------------------------------"
        echo "1. List Images"
        echo "2. Save Single Image"
        echo "3. Save ALL Images (creates the transfer bundle)"
        echo "4. Load Single Image"
        echo "5. Load ALL Images (from bundle, local load only — no registry push)"
        echo "6. Remove Image"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) list_images ;;
            2) save_image_single ;;
            3) save_all_images ;;
            4) load_image_single ;;
            5) load_all_images ;;
            6) remove_image ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

###########################################################
# DATABASE — auto-detects a Postgres-backed service instead
# of assuming one is named "db".
###########################################################

db_backup() {
    require_project
    local svc; svc=$(find_postgres_service)
    if [[ -z "$svc" ]]; then
        warn "Could not auto-detect a Postgres service (looked for POSTGRES_USER env var)."
        svc=$(select_service)
        [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
        is_postgres_service "$svc" || { error "$svc does not look like a Postgres container."; return 1; }
    fi
    local name; name=$(get_container_name "$svc")
    local ts out; ts=$(date +%Y%m%d_%H%M%S); out="$BACKUP_DIR/${ENVIRONMENT}_${svc}_${ts}.sql.gz"
    info "Backing up $svc ($name) -> $out"
    info "(pg_dump gives no progress output — please wait, this is normal for larger databases)"
    docker exec "$name" sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' | gzip > "$out" \
        && success "Backup saved: $out" || { error "Backup failed."; rm -f "$out"; }
}

db_restore() {
    require_project
    local svc; svc=$(select_service)
    [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
    is_postgres_service "$svc" || { error "$svc does not look like a Postgres container."; return 1; }
    local name; name=$(get_container_name "$svc")
    ls "$BACKUP_DIR"/*.sql.gz 2>/dev/null || { warn "No backups found."; return; }
    read -rp "Backup filename to restore : " FILE
    local full="$BACKUP_DIR/$FILE"
    [[ -f "$full" ]] || { error "Not found: $full"; return 1; }
    confirm "This OVERWRITES data in $svc. Continue?" || return
    info "Restoring (no progress output from psql — please wait, this is normal)..."
    gunzip -c "$full" | docker exec -i "$name" sh -c 'psql -U "$POSTGRES_USER" "$POSTGRES_DB"' \
        && success "Restore complete." || error "Restore failed."
}

menu_database() {
    while true; do
        banner
        echo "DATABASE ($ENVIRONMENT)"
        echo "--------------------------------------"
        echo "No service needs to be named 'db' — this auto-detects whichever"
        echo "service has Postgres env vars set, so it works even if renamed."
        echo "Backups save to: $BACKUP_DIR"
        echo "--------------------------------------"
        echo "1. Backup Database (auto-detects Postgres service)"
        echo "2. Restore Database (OVERWRITES current data — irreversible)"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) db_backup ;;
            2) db_restore ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

###########################################################
# VOLUME MANAGEMENT
###########################################################

list_volumes() { docker volume ls; }

inspect_volume() {
    docker volume ls; echo ""
    read -rp "Volume name to inspect: " vol
    docker volume inspect "$vol" 2>/dev/null || error "Not found."
}

remove_volume() {
    docker volume ls; echo ""
    read -rp "Volume name to remove: " vol
    confirm "Remove volume '$vol'? Irreversible if it holds data." && docker volume rm "$vol"
}

compose_down_remove_volumes() {
    require_project
    warn "This deletes ALL volumes for $ENVIRONMENT — database and storage data included."
    confirm "Proceed with 'docker compose down -v'?" || return
    confirm "Really sure? This cannot be undone." || return
    dc down -v
    success "Containers and volumes removed."
}

menu_volumes() {
    while true; do
        banner
        echo "VOLUME MANAGEMENT"
        echo "--------------------------------------"
        echo "Volumes are where persistent data actually lives — database"
        echo "files, uploaded documents, etc. Removing one deletes that data."
        echo "This is NOT scoped to one project — it lists ALL Docker volumes"
        echo "on this host, so double-check the name before removing anything."
        echo "--------------------------------------"
        echo "1. List Volumes"
        echo "2. Inspect Volume"
        echo "3. Remove Volume"
        echo "4. Compose Down + Remove Volumes (irreversible)"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) list_volumes ;;
            2) inspect_volume ;;
            3) remove_volume ;;
            4) compose_down_remove_volumes ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

###########################################################
# DOCKER SERVICE & HOST MANAGEMENT
# Host-wide, not scoped to this project — restarting the Docker
# daemon or force-killing a container affects EVERYTHING running
# on this host, across every project, not just this one.
###########################################################

has_systemctl() { command -v systemctl >/dev/null 2>&1; }

docker_daemon_status() {
    if has_systemctl; then
        sudo systemctl status docker --no-pager
    else
        warn "systemctl not found on this host — falling back to 'docker info'."
        docker info
    fi
}

docker_daemon_start() {
    if has_systemctl; then
        sudo systemctl start docker && success "Docker daemon started."
    else
        error "systemctl not available — start Docker manually for this platform (e.g. Docker Desktop)."
    fi
}

docker_daemon_stop() {
    warn "This stops the Docker daemon — EVERY container on this host stops,"
    warn "across ALL projects, not just this one. Containers won't restart"
    warn "automatically until the daemon is started again."
    confirm "Really stop the Docker daemon?" || return
    if has_systemctl; then
        sudo systemctl stop docker && success "Docker daemon stopped."
    else
        error "systemctl not available — stop Docker manually for this platform."
    fi
}

docker_daemon_restart() {
    warn "This restarts the Docker daemon — EVERY container on this host"
    warn "restarts, across ALL projects, not just this one."
    confirm "Really restart the Docker daemon?" || return
    if has_systemctl; then
        sudo systemctl restart docker && success "Docker daemon restarted."
        info "Give it a few seconds, then check Deployment > Health Check for this project."
    else
        error "systemctl not available — restart Docker manually for this platform."
    fi
}

docker_daemon_enable() {
    if has_systemctl; then
        sudo systemctl enable docker && success "Docker enabled to start on boot."
    else
        error "systemctl not available on this platform."
    fi
}

docker_daemon_logs() {
    if has_systemctl && command -v journalctl >/dev/null 2>&1; then
        sudo journalctl -u docker -n 100 --no-pager
    else
        warn "journalctl not available — check your platform's Docker daemon log location manually"
        warn "(e.g. /var/log/docker.log on some distros, or Docker Desktop's own log viewer)."
    fi
}

show_daemon_config() {
    local cfg="/etc/docker/daemon.json"
    if [[ -f "$cfg" ]]; then
        info "Contents of $cfg:"
        echo ""
        cat "$cfg"
    else
        warn "$cfg does not exist — Docker is running with default daemon settings."
        info "This is the file you'd edit to add insecure-registries for an internal registry (see Registry menu)."
    fi
}

# Force-kills a single container, chosen from ALL containers on the
# host (not just this project) — for something stuck/unresponsive that
# a normal 'docker stop' isn't handling.
force_kill_container() {
    local name; name=$(select_any_container false)
    [[ -z "$name" ]] && { error "Invalid selection."; return 1; }
    warn "SIGKILL is sent immediately — no graceful shutdown, no cleanup handlers run."
    confirm "Force kill '$name'?" || return
    docker kill "$name" && success "$name killed." || error "Failed to kill $name."
}

# Nuclear option — kills every running container on the host, across
# every project. Double-confirmed on purpose.
force_kill_all_containers() {
    local running; running=$(docker ps -q)
    if [[ -z "$running" ]]; then
        info "No running containers on this host."
        return
    fi
    echo ""
    docker ps --format '{{.Names}} ({{.Image}})'
    echo ""
    warn "This force-kills EVERY running container listed above, on this ENTIRE host,"
    warn "across every project — not just the one currently selected."
    confirm "Are you sure you want to kill ALL of these?" || return
    confirm "This cannot be undone once sent. Really proceed?" || return
    docker kill $(docker ps -q) && success "All running containers killed." || error "Some containers failed to kill."
}

# Force-removes a container (running or stopped) — for cleaning up
# something docker won't let you remove normally.
force_remove_container() {
    local name; name=$(select_any_container true)
    [[ -z "$name" ]] && { error "Invalid selection."; return 1; }
    warn "This force-removes '$name' (running containers are killed first, no graceful stop)."
    confirm "Force remove '$name'?" || return
    docker rm -f "$name" && success "$name removed." || error "Failed to remove $name."
}

menu_docker_service() {
    while true; do
        banner
        echo "DOCKER SERVICE & HOST MANAGEMENT"
        echo "--------------------------------------"
        echo "HOST-WIDE, not scoped to this project. Daemon restart/stop and"
        echo "force-kill/remove affect ALL containers on this host, across"
        echo "every project — double-check before confirming anything here."
        echo "--------------------------------------"
        echo " 1. Docker Daemon Status"
        echo " 2. Start Docker Daemon"
        echo " 3. Stop Docker Daemon"
        echo " 4. Restart Docker Daemon"
        echo " 5. Enable Docker on Boot"
        echo " 6. Show Docker Daemon Logs"
        echo " 7. Show Daemon Config (/etc/docker/daemon.json)"
        echo " 8. Force Kill a Container (any project, host-wide)"
        echo " 9. Force Kill ALL Running Containers (host-wide, double-confirmed)"
        echo "10. Force Remove a Container (any project, host-wide)"
        echo " 0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) docker_daemon_status ;;
            2) docker_daemon_start ;;
            3) docker_daemon_stop ;;
            4) docker_daemon_restart ;;
            5) docker_daemon_enable ;;
            6) docker_daemon_logs ;;
            7) show_daemon_config ;;
            8) force_kill_container ;;
            9) force_kill_all_containers ;;
            10) force_remove_container ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

###########################################################
# LIVE DASHBOARD
###########################################################

live_dashboard() {
    require_project
    # Redraw in place instead of full-screen `clear` every cycle — same
    # data refreshed every time (service status/health still needs to
    # be re-checked each cycle to catch a crash while you're watching;
    # that part isn't being skipped, just the presentation is smoother).
    tput civis 2>/dev/null   # hide cursor while the dashboard is running
    trap 'tput cnorm 2>/dev/null; trap - SIGINT; return 0' SIGINT

    clear
    while true; do
        tput cup 0 0 2>/dev/null   # move to top-left instead of clearing
        echo "========================================================"
        echo "                    Live Dashboard"
        echo "========================================================"
        echo ""
        echo "Environment : $(echo "$ENVIRONMENT" | tr '[:lower:]' '[:upper:]')"
        echo ""
        printf "%-20s %-14s %-12s\n" "SERVICE" "STATUS" "HEALTH"
        echo "--------------------------------------------------------"
        local names=()
        while IFS= read -r s; do
            [[ -z "$s" ]] && continue
            local name status health
            name=$(get_container_name "$s")
            [[ -z "$name" ]] && { printf "%-20s %-14s %-12s\n" "$s" "no container" "-"; continue; }
            names+=("$name")
            status=$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || echo "N/A")
            health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}' "$name" 2>/dev/null || echo "-")
            printf "%-20s %-14s %-12s\n" "$s" "$status" "$health"
        done < <(get_services)
        echo ""
        echo "CPU / Memory:"
        [[ ${#names[@]} -gt 0 ]] && docker stats --no-stream --format "  {{.Name}}: CPU {{.CPUPerc}}  MEM {{.MemPerc}}" "${names[@]}" 2>/dev/null
        echo ""
        echo "Refreshing every 3s — Ctrl+C to exit to menu"
        tput ed 2>/dev/null   # erase any leftover text from a longer previous frame
        sleep 3
    done
}

###########################################################
# SYSTEM
###########################################################

disk_usage()  { docker system df; }

resource_report() {
    require_project
    echo "RESOURCE REPORT ($ENVIRONMENT)"
    echo "--------------------------------------------------------"
    printf "%-16s %-8s %-12s %-10s %-8s\n" "SERVICE" "CPU" "MEMORY" "RESTARTS" "UPTIME"
    echo "--------------------------------------------------------"
    while IFS= read -r s; do
        [[ -z "$s" ]] && continue
        local name; name=$(get_container_name "$s")
        if [[ -z "$name" ]] || ! docker ps --format '{{.Names}}' | grep -qx "$name"; then
            printf "%-16s %-8s %-12s %-10s %-8s\n" "$s" "-" "-" "-" "not running"
            continue
        fi
        local stat_line cpu mem restarts started started_epoch now_epoch uptime
        stat_line=$(docker stats --no-stream --format "{{.CPUPerc}}|{{.MemUsage}}" "$name" 2>/dev/null)
        cpu="${stat_line%%|*}"; mem="${stat_line##*|}"; mem="${mem%% / *}"
        restarts=$(docker inspect -f '{{.RestartCount}}' "$name" 2>/dev/null)
        started=$(docker inspect -f '{{.State.StartedAt}}' "$name" 2>/dev/null)
        started_epoch=$(date -d "$started" +%s 2>/dev/null || echo 0)
        now_epoch=$(date +%s)
        uptime=$([[ "$started_epoch" -gt 0 ]] && echo "$(( (now_epoch - started_epoch) / 86400 ))d" || echo "N/A")
        printf "%-16s %-8s %-12s %-10s %-8s\n" "$s" "$cpu" "$mem" "$restarts" "$uptime"
    done < <(get_services)
}

cleanup() {
    confirm "Run 'docker system prune -f'?" || return
    info "Scanning for unused data (please wait, can take a moment before any output appears)..."
    docker system prune -f
}

menu_system() {
    while true; do
        banner
        echo "SYSTEM"
        echo "--------------------------------------"
        echo "For live per-service CPU/MEM + status/health together,"
        echo "use Main Menu > Live Dashboard instead of anything here."
        echo "Cleanup removes unused Docker data host-wide, not just this project."
        echo "--------------------------------------"
        echo "1. Docker Disk Usage"
        echo "2. Cleanup (prune unused data)"
        echo "3. Resource Report (one-shot snapshot table)"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) disk_usage ;;
            2) cleanup ;;
            3) resource_report ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

###########################################################
# FULL PROJECT BACKUP & RESTORE
###########################################################

full_backup() {
    require_project
    get_version
    local ts workdir out
    ts=$(date +%Y%m%d_%H%M%S)
    workdir=$(mktemp -d)
    mkdir -p "$workdir"/{images,database,logs,env,compose}

    info "Saving images (no progress bar — please wait, can take a few minutes total)..."
    while IFS= read -r svc || [[ -n "$svc" ]]; do
        [[ -z "$svc" ]] && continue
        local ref; ref=$(get_service_image "$svc")
        [[ -z "$ref" ]] && continue
        docker image inspect "$ref" >/dev/null 2>&1 \
            && docker save "$ref" | gzip > "$workdir/images/${ref//[:\/]/_}.tar.gz" \
            || warn "$ref not found locally — skipped."
    done < <(get_services)

    info "Backing up database (auto-detected — pg_dump gives no progress output, please wait)..."
    local dbsvc; dbsvc=$(find_postgres_service)
    if [[ -n "$dbsvc" ]]; then
        local dbname; dbname=$(get_container_name "$dbsvc")
        docker exec "$dbname" sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' \
            | gzip > "$workdir/database/db_${ts}.sql.gz" || warn "DB backup failed."
    else
        warn "No Postgres service detected — database backup skipped."
    fi

    info "Dumping logs..."
    dc logs --no-color --timestamps > "$workdir/logs/compose-logs_${ts}.log" 2>/dev/null || true

    info "Copying env + compose files..."
    [[ -f "$ENV_FILE" ]] && cp "$ENV_FILE" "$workdir/env/" 2>/dev/null
    cp "$COMPOSE_FILE" "$workdir/compose/" 2>/dev/null || true

    info "Compressing final archive (please wait, no progress bar for this step)..."
    out="$BACKUP_DIR/backup_${ts}"
    if command -v zip >/dev/null 2>&1; then
        (cd "$workdir" && zip -rq "${out}.zip" .); out="${out}.zip"
    else
        tar -czf "${out}.tar.gz" -C "$workdir" .; out="${out}.tar.gz"
    fi
    rm -rf "$workdir"
    warn "Archive contains secrets/DB dump — store securely."
    success "Backup created: $out"
}

full_restore() {
    ls "$BACKUP_DIR"/backup_*.zip "$BACKUP_DIR"/backup_*.tar.gz 2>/dev/null \
        || { warn "No backups found."; return; }
    read -rp "Backup filename to restore: " FILE
    local full="$BACKUP_DIR/$FILE"
    [[ -f "$full" ]] || { error "Not found: $full"; return 1; }
    confirm "This overwrites current DB/config. Irreversible. Continue?" || return

    local workdir; workdir=$(mktemp -d)
    info "Extracting archive (please wait, no progress bar for this step)..."
    if [[ "$FILE" == *.zip ]]; then unzip -q "$full" -d "$workdir"; else tar -xzf "$full" -C "$workdir"; fi

    info "Loading images (please wait, this can take a few minutes)..."
    find "$workdir/images" -name '*.tar.gz' 2>/dev/null | while read -r f; do
        gunzip -c "$f" | docker load
    done

    local dbdump; dbdump=$(find "$workdir/database" -name '*.sql.gz' 2>/dev/null | head -n1)
    if [[ -n "$dbdump" ]]; then
        local dbsvc; dbsvc=$(find_postgres_service)
        if [[ -n "$dbsvc" ]] && confirm "Restore database from $(basename "$dbdump")?"; then
            local dbname; dbname=$(get_container_name "$dbsvc")
            info "Restoring database (no progress output from psql — please wait)..."
            gunzip -c "$dbdump" | docker exec -i "$dbname" sh -c 'psql -U "$POSTGRES_USER" "$POSTGRES_DB"'
        fi
    fi

    confirm "Restore env file?" && cp "$workdir"/env/* "$PROJECT_DIR/" 2>/dev/null
    rm -rf "$workdir"
    success "Restore complete. Review and redeploy manually."
}

menu_backup() {
    while true; do
        banner
        echo "FULL PROJECT BACKUP & RESTORE"
        echo "--------------------------------------"
        echo "This is the 'everything' backup: images + database + logs +"
        echo "env file + compose file, all in one archive in $BACKUP_DIR."
        echo "(For JUST the database, use the Database menu instead — faster,"
        echo " and what you'd normally use for routine backups.)"
        echo "Contains secrets — treat the output file as sensitive."
        echo "--------------------------------------"
        echo "1. Full Backup"
        echo "2. Full Restore (OVERWRITES current DB/config — irreversible)"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) full_backup ;;
            2) full_restore ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

###########################################################
# MAIN MENU
###########################################################

discover_compose_file   # initial project selection on startup

while true; do
    banner
    echo "MAIN MENU"
    echo "--------------------------------------"
    echo "Grouped by workflow: setup once, then build->release->deploy is the"
    echo "core loop. Observability is next. Host-wide / destructive stuff is"
    echo "at the bottom so it isn't hit by accident."
    echo ""
    echo "  SETUP"
    echo "   1. Setup & Diagnostics       - run first / when something's broken"
    echo "   2. Environment File          - view/edit .env for this environment"
    echo ""
    echo "  SHIP (build -> release -> deploy)"
    echo "   3. Build                     - compile images from source (dev only)"
    echo "   4. Registry & Image Transfer - push/pull/bundle for airgap transfer"
    echo "   5. Release Management        - versioned deploys, rollback, history"
    echo "   6. Deployment                - start/stop/restart/update containers"
    echo ""
    echo "  OBSERVE"
    echo "   7. Live Dashboard            - all services at a glance, auto-refresh"
    echo "   8. Logs                      - watch live or save to file"
    echo ""
    echo "  DATA"
    echo "   9. Database                  - Postgres backup/restore only"
    echo "  10. Full Project Backup       - everything (images+db+env) in one archive"
    echo "  11. Volume Management         - persistent data volumes (careful!)"
    echo ""
    echo "  HOST-WIDE (affects all projects on this host)"
    echo "  12. Image Management          - list/save/load image files"
    echo "  13. System                    - Docker disk usage + cleanup"
    echo "  14. Docker Service & Host Mgmt - daemon control, force-kill"
    echo ""
    echo "  0. Exit"
    echo ""
    read -rp "Select Option : " OPTION
    case $OPTION in
        1)  menu_setup ;;
        2)  menu_env ;;
        3)  menu_build ;;
        4)  menu_registry ;;
        5)  menu_release ;;
        6)  menu_deploy ;;
        7)  live_dashboard ;;
        8)  menu_logs ;;
        9)  menu_database ;;
        10) menu_backup ;;
        11) menu_volumes ;;
        12) menu_images ;;
        13) menu_system ;;
        14) menu_docker_service ;;
        0)  exit 0 ;;
        *)  error "Invalid option"; pause ;;
    esac
done