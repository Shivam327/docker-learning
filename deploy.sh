#!/bin/bash

set -uo pipefail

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

# Load the saved config WITHOUT `source`ing it. Sourcing expands the file as bash,
# so a $ in a stored password (e.g. ...$july1568...) either expands to garbage or,
# under `set -u`, aborts with "unbound variable". Parsing KEY=VALUE literally reads
# every value exactly as stored (no expansion, no code execution) and transparently
# handles BOTH the old double-quoted files and the new single-quoted ('\'' escaped) ones.
_load_conf() {
    [[ -f "$CREDENTIALS_FILE" ]] || return 0
    local line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"                                   # tolerate CRLF
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        [[ "$line" != *=* ]] && continue
        key="${line%%=*}"; key="${key//[[:space:]]/}"
        [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue  # ignore junk keys
        val="${line#*=}"
        if [[ "$val" == \'*\' ]]; then                        # single-quoted (new, safe) format
            val="${val#\'}"; val="${val%\'}"
            val="${val//\'\\\'\'/\'}"                          # unescape '\'' -> '
        elif [[ "$val" == \"*\" ]]; then                      # old double-quoted format -> take literally
            val="${val#\"}"; val="${val%\"}"
        fi
        printf -v "$key" '%s' "$val"                          # assign, no eval
    done < "$CREDENTIALS_FILE"
}
_load_conf

for arg in "$@"; do
    case "$arg" in
        --push-target=*) PUSH_TARGET="${arg#*=}" ;;
    esac
done

COMPOSE_FILE=""
PROJECT_DIR=""
ENV_FILE=""

NETWORK_MODE="${NETWORK_MODE:-}"
ENVIRONMENT="${DEPLOY_ENV:-}"
[[ -z "$NETWORK_MODE" ]] && { [[ -n "$REGISTRY_URL" ]] && NETWORK_MODE="private" || NETWORK_MODE="open"; }
[[ -z "$ENVIRONMENT" ]] && ENVIRONMENT="$NETWORK_MODE"

# Export so `dc config/pull/up` can interpolate them — the private compose
# references ${REGISTRY_URL}/... for its image names, which is what makes a
# private host pull from the internal registry instead of Docker Hub. The
# export attribute persists across later reassignments (Configure Registry,
# Switch Network Mode), so exporting once here is enough.
export DOCKER_USERNAME REGISTRY_URL

# Build/pull for the amd64 fleet regardless of build host (Windows Docker Desktop
# already defaults to linux/amd64; this also protects against ARM build hosts).
# BUILDX_NO_DEFAULT_ATTESTATIONS drops the BuildKit provenance/SBOM attestation so
# `docker push` stops warning "only the available single-platform image was pushed"
# (an unknown env var is harmlessly ignored on older Docker — safer than a flag).
export DOCKER_DEFAULT_PLATFORM="${DOCKER_DEFAULT_PLATFORM:-linux/amd64}"
export BUILDX_NO_DEFAULT_ATTESTATIONS="${BUILDX_NO_DEFAULT_ATTESTATIONS:-1}"

ENV_LABELS_FILE="$HOME/.deploy-environments.conf"
DEFAULT_ENV_LABELS=(dev uat prod-db prod-admin prod-client)

# Remote transfer (SFTP/SCP) — saved targets: name,host,user,port,keypath,dest_dir
# Only the .pem PATH is stored; passwords are NEVER saved (prompted each time).
SERVERS_FILE="$HOME/.deploy-servers.conf"

# Preserve-on-source (not hard-reset) so a compose/project pick saved in
# $CREDENTIALS_FILE (sourced above) survives a restart instead of being wiped.
COMPOSE_FILE_OPEN="${COMPOSE_FILE_OPEN:-}"
COMPOSE_FILE_PRIVATE="${COMPOSE_FILE_PRIVATE:-}"

C_RESET="\033[0m"; C_RED="\033[31m"; C_GREEN="\033[32m"
C_YELLOW="\033[33m"; C_BLUE="\033[34m"

info()    { echo -e "${C_BLUE}[INFO]${C_RESET}  $*"; }
success() { echo -e "${C_GREEN}[ OK ]${C_RESET}  $*"; }
warn()    { echo -e "${C_YELLOW}[WARN]${C_RESET}  $*"; }
error()   { echo -e "${C_RED}[FAIL]${C_RESET}  $*"; }

pause() { echo ""; read -rp "Press Enter to continue..."; }

spinner() {
    local pid="$1" msg="$2" i=0 start=$SECONDS
    local frames='|/-\'
    if [[ ! -t 1 ]]; then echo "  $msg (working, please wait...)"; return; fi
    tput civis 2>/dev/null
    while kill -0 "$pid" 2>/dev/null; do
        printf "\r  ${C_BLUE}%s${C_RESET} %s (%ss)" "${frames:i++%4:1}" "$msg" "$((SECONDS - start))"
        sleep 0.3
    done
    tput cnorm 2>/dev/null
    printf "\r\033[K"
}

RUN_LOG=""
open_run_log() {
    RUN_LOG="$LOG_DIR/deploy.log"
    if ! { : >> "$RUN_LOG"; } 2>/dev/null; then RUN_LOG=""; return; fi
    {
        echo ""
        echo "════════════════════════════════════════════════════════"
        echo "▶ $(echo "${1^^}" | tr '_-' '  ')   $(date '+%Y-%m-%d %H:%M:%S')   [env:$ENVIRONMENT net:$NETWORK_MODE]"
        echo "════════════════════════════════════════════════════════"
    } >> "$RUN_LOG"
    info "Logging to: $RUN_LOG"
}
logboth() {
    echo -e "$*"
    [[ -n "$RUN_LOG" ]] && printf '%s %s\n' "$(date '+%H:%M:%S')" "$(echo -e "$*" | sed 's/\x1b\[[0-9;]*m//g')" >> "$RUN_LOG"
}

# One-line audit trail to the same deploy.log — for state-changing actions
# (deploy, redeploy, update, promote, rollback, bundle create/import) that
# don't warrant a full banner block. Usage: audit "DEPLOY" "tag=v1 result=ok"
audit() {
    mkdir -p "$LOG_DIR" 2>/dev/null
    printf '%s ● %-14s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$ENVIRONMENT" "$2" >> "$LOG_DIR/deploy.log" 2>/dev/null || true
}

confirm() {
    local msg="$1"
    # Read from the controlling terminal explicitly: confirm() is often called
    # inside `while … done <<< "$list"` loops whose stdin is the list, not the
    # keyboard — without </dev/tty the read hits EOF and every prompt auto-answers
    # "No" (e.g. Release Orchestration silently skipping a tier).
    read -rp "$(echo -e "${C_YELLOW}${msg} [y/N]: ${C_RESET}")" REPLY </dev/tty
    [[ "$REPLY" =~ ^[Yy]$ ]]
}

# --- Shared helpers (dedup + consistent messages) ---

# Pick a service (menu goes to stderr); prints the name or errors and returns 1.
pick_service() {
    local s; s=$(select_service)
    [[ -z "$s" ]] && { error "Invalid selection." >&2; return 1; }
    echo "$s"
}

# Multi-select over compose services. Accepts space/comma-separated numbers,
# ranges (e.g. 2-4), or 'all'. Prints the chosen names space-separated on
# stdout (menu -> stderr). Returns 1 if nothing valid chosen.
pick_services() {
    local all=() s
    while IFS= read -r s; do [[ -n "$s" ]] && all+=("$s"); done < <(get_services)
    [[ ${#all[@]} -eq 0 ]] && { error "No services found." >&2; return 1; }
    echo "Select service(s) — e.g. '1 3', '2-4', 'all', or Enter for ALL:" >&2
    local i=1; for s in "${all[@]}"; do echo "  $i. $s" >&2; i=$((i + 1)); done
    local input; read -rp "Selection [Enter = all]: " input
    if [[ -z "$input" || "$input" =~ ^[Aa]([Ll][Ll])?$ ]]; then printf '%s\n' "${all[@]}"; return; fi
    local out=() tok j
    for tok in ${input//,/ }; do
        if [[ "$tok" =~ ^[0-9]+-[0-9]+$ ]]; then
            for ((j=${tok%-*}; j<=${tok#*-}; j++)); do (( j>=1 && j<=${#all[@]} )) && out+=("${all[$((j-1))]}"); done
        elif [[ "$tok" =~ ^[0-9]+$ ]]; then
            (( tok>=1 && tok<=${#all[@]} )) && out+=("${all[$((tok-1))]}")
        fi
    done
    [[ ${#out[@]} -eq 0 ]] && { error "No valid selection." >&2; return 1; }
    printf '%s\n' "${out[@]}" | awk '!seen[$0]++'   # de-dupe, preserve order
}

# require_project + a present .env, in one guard.
need_project_env() {
    require_project
    [[ -f "$ENV_FILE" ]] || { error "$ENV_FILE not found — create/select it in the Environment menu."; return 1; }
}

# Resolve a service's container name (exists), or error+return 1.
container_of() {
    local name; name=$(get_container_name "$1")
    [[ -z "$name" ]] && { error "No container for '$1' (not created yet?)."; return 1; }
    echo "$name"
}

# Resolve a service's container and require it to be running, or error+return 1.
require_running() {
    local name; name=$(container_of "$1") || return 1
    docker ps --format '{{.Names}}' | grep -qx "$name" || { error "'$1' ($name) is not running."; return 1; }
    echo "$name"
}

# Fail early with a friendly message if the Docker daemon isn't reachable.
require_docker() {
    docker info >/dev/null 2>&1 || {
        error "Docker daemon not reachable — start Docker Desktop / the docker service, then retry."
        return 1
    }
}

banner() {
    clear
    local reg builds
    if [[ "$NETWORK_MODE" == "private" ]]; then reg="reg ${REGISTRY_URL:-<unset>}"; else reg="Docker Hub"; fi
    [[ "$NETWORK_MODE" == "open" ]] && builds="on" || builds="off"
    printf '=== P9 eKYC Deploy ===  %s · %s · %s · builds:%s\n' \
        "$ENVIRONMENT" "$NETWORK_MODE" "$reg" "$builds"
    printf 'compose: %s | env: %s\n\n' "${COMPOSE_FILE:-<none>}" "${ENV_FILE:-<none>}"
}


# --- Discovery ---
find_compose_candidates() {
    local search_dir="${1:-.}"
    find "$search_dir" -maxdepth 2 \
        \( -iname "docker-compose.yml" -o -iname "docker-compose.yaml" \
           -o -iname "compose.yml"     -o -iname "compose.yaml" \
           -o -iname "docker-compose.*.yml" -o -iname "docker-compose.*.yaml" \) \
        -not -path "*/node_modules/*" -not -path "*/.git/*" 2>/dev/null | sort -u
}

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

discover_compose_file() {
    local cache_var="COMPOSE_FILE_${NETWORK_MODE^^}"
    local cached="${!cache_var:-}"

    if [[ -n "$cached" && -f "$cached" ]]; then
        COMPOSE_FILE="$cached"
    else
        local conventional=""
        if [[ "$NETWORK_MODE" == "open" ]]; then
            [[ -f "./docker-compose.dev.yml" ]] && conventional="./docker-compose.dev.yml" || conventional="./docker-compose.yml"
        else
            conventional="./docker-compose.yml"
        fi

        if [[ -f "$conventional" ]]; then
            COMPOSE_FILE="$conventional"
        else
            COMPOSE_FILE=$(pick_compose_file "$NETWORK_MODE")
        fi
        [[ -z "$COMPOSE_FILE" || ! -f "$COMPOSE_FILE" ]] && { error "No valid compose file selected."; return 1; }
        printf -v "$cache_var" '%s' "$COMPOSE_FILE"
    fi

    PROJECT_DIR=$(cd "$(dirname "$COMPOSE_FILE")" && pwd)
    if [[ "$NETWORK_MODE" == "open" && -f "$PROJECT_DIR/.env.dev" ]]; then
        ENV_FILE="$PROJECT_DIR/.env.dev"
    else
        ENV_FILE="$PROJECT_DIR/.env"
    fi

    IMAGE_DIR="$PROJECT_DIR/.deploy-data/images"
    BUNDLE_DIR="$IMAGE_DIR/bundles"   # transfer bundles (Save ALL)
    SINGLE_DIR="$IMAGE_DIR/singles"   # single-image tars (Save Single)
    LOG_DIR="$PROJECT_DIR/.deploy-data/logs"
    BACKUP_DIR="$PROJECT_DIR/.deploy-data/backups"
    mkdir -p "$BUNDLE_DIR" "$SINGLE_DIR" "$LOG_DIR" "$BACKUP_DIR"

    # Persist the resolved compose/project pick per mode so a manual selection
    # (Setup > (Re)select Compose Project) sticks across restarts. Only after the
    # first run has created $CREDENTIALS_FILE — before that the wizard owns setup.
    [[ -f "$CREDENTIALS_FILE" ]] && save_all_registry_config >/dev/null 2>&1
}

dc() {
    docker compose -f "$COMPOSE_FILE" --project-directory "$PROJECT_DIR" "$@"
}

get_services() {
    dc config --services 2>/dev/null
}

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
        echo "${containers[$((num - 1))]}" | awk '{print $1}'
    else
        echo ""
    fi
}

get_container_name() {
    local svc="$1"
    local cid
    cid=$(dc ps -a -q "$svc" 2>/dev/null | head -n1)
    [[ -z "$cid" ]] && { echo ""; return 1; }
    docker inspect -f '{{.Name}}' "$cid" 2>/dev/null | sed 's#^/##'
}

get_service_image() {
    local svc="$1"
    if command -v jq >/dev/null 2>&1; then
        dc config --format json 2>/dev/null | jq -r --arg s "$svc" '.services[$s].image // empty'
        return
    fi
    dc config 2>/dev/null | awk -v target="$svc" '
        /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { svc=$1; gsub(":","",svc); next }
        svc == target && /^[[:space:]]*image:[[:space:]]*/ {
            line=$0; sub(/^[[:space:]]*image:[[:space:]]*/,"",line)
            gsub(/^["'\''"]|["'\''"]$/,"",line); print line; exit
        }'
}

is_postgres_service() {
    local svc="$1"
    local name; name=$(get_container_name "$svc")
    [[ -z "$name" ]] && return 1
    docker exec "$name" printenv POSTGRES_USER >/dev/null 2>&1
}

find_postgres_service() {
    while IFS= read -r s; do
        [[ -n "$s" ]] && is_postgres_service "$s" && { echo "$s"; return; }
    done < <(get_services)
    echo ""
}

is_minio_service() {
    local svc="$1"
    local name; name=$(get_container_name "$svc")
    [[ -z "$name" ]] && return 1
    docker exec "$name" printenv MINIO_ROOT_USER >/dev/null 2>&1
}

find_minio_service() {
    while IFS= read -r s; do
        [[ -n "$s" ]] && is_minio_service "$s" && { echo "$s"; return; }
    done < <(get_services)
    echo ""
}

is_vault_service() {
    local svc="$1"
    local name; name=$(get_container_name "$svc")
    [[ -z "$name" ]] && return 1
    docker exec "$name" printenv VAULT_ADDR >/dev/null 2>&1
}

find_vault_service() {
    while IFS= read -r s; do
        [[ -n "$s" ]] && is_vault_service "$s" && { echo "$s"; return; }
    done < <(get_services)
    echo ""
}

require_project() {
    if [[ -z "$COMPOSE_FILE" ]]; then
        warn "No project selected yet."
        discover_compose_file
    fi
}

ensure_env_labels_file() {
    [[ -f "$ENV_LABELS_FILE" ]] || printf "%s\n" "${DEFAULT_ENV_LABELS[@]}" > "$ENV_LABELS_FILE"
}

select_env_label() {
    ensure_env_labels_file
    local labels=(); while IFS= read -r l; do [[ -n "$l" ]] && labels+=("$l"); done < "$ENV_LABELS_FILE"
    echo "Environment label (current: $ENVIRONMENT):" >&2
    local i=1
    for l in "${labels[@]}"; do echo "  $i. $l" >&2; i=$((i + 1)); done
    echo "  a. + add a new label" >&2
    read -rp "Select [Enter = keep current]: " sel
    if [[ "$sel" == "a" ]]; then
        read -rp "New label (e.g. prod-client): " nl
        nl=$(echo "$nl" | xargs)
        [[ -z "$nl" ]] && { warn "No label entered — keeping $ENVIRONMENT."; return; }
        grep -qxF "$nl" "$ENV_LABELS_FILE" 2>/dev/null || echo "$nl" >> "$ENV_LABELS_FILE"
        ENVIRONMENT="$nl"
    elif [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#labels[@]} )); then
        ENVIRONMENT="${labels[$((sel - 1))]}"
    fi
}

set_context() {
    echo "Network mode (current: $NETWORK_MODE):"
    echo "  1. open    — Docker Hub, builds allowed (dev machine, open internet)"
    echo "  2. private — internal registry, no builds (UAT/prod inside the network)"
    read -rp "Select [Enter = keep current]: " m
    case "$m" in
        1) NETWORK_MODE="open" ;;
        2) NETWORK_MODE="private" ;;
    esac
    echo ""
    select_env_label
    discover_compose_file
    save_all_registry_config >/dev/null   # persist NETWORK_MODE + DEPLOY_ENV (survives restart)
    success "Network: $NETWORK_MODE | env: $ENVIRONMENT | compose: $COMPOSE_FILE"
    info "Saved — this network mode + label will be remembered next launch."
}

# Runs once, on the very first launch (no saved config yet). Walks the one
# ordering that matters — network mode/label, then registry (private only), then
# a readiness check — so a newcomer lands on a working setup instead of a bare
# menu. set_context persists config, so this never runs again after it completes.
first_run_wizard() {
    banner
    echo "Welcome — first-time setup (runs once)."
    echo "--------------------------------------------------------"
    echo "The key setting is NETWORK MODE — it controls the registry, whether"
    echo "builds run, and which compose file is used:"
    echo "  open    = dev machine: Docker Hub, builds allowed"
    echo "  private = UAT/prod inside the network: internal registry, no builds"
    echo "--------------------------------------------------------"
    echo ""
    set_context   # network mode + env label + compose discovery + persist
    if [[ "$NETWORK_MODE" == "private" && -z "${REGISTRY_URL:-}" ]]; then
        echo ""
        echo "Private mode pulls from your internal registry — let's set it up."
        confirm "Configure registry credentials now?" && configure_registry_credentials
    fi
    echo ""
    info "Running a readiness check..."
    echo ""
    doctor
    echo ""
    info "Setup done. You can re-run this anytime via Setup > Readiness Check / Switch Network Mode."
    pause
}


# --- Setup & Diagnostics ---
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
    else
        error "No compose project selected."; ok=0
    fi
    echo ""
    [[ $ok -eq 1 ]] && success "Prerequisites look good." || error "Fix the items above."
}

compose_validate() {
    require_project
    info "Resolving $COMPOSE_FILE with $ENV_FILE ..."
    if dc --env-file "$ENV_FILE" config > /tmp/resolved_compose.yml 2>/tmp/compose_err.log; then
        success "Compose file is valid. Resolved config: /tmp/resolved_compose.yml"
        # Surface (don't hide) unset-variable warnings — these are the classic
        # "declared in compose, forgot in .env → resolved empty" bugs.
        local warns; warns=$(grep -iE 'variable is not set|defaulting to a blank' /tmp/compose_err.log 2>/dev/null)
        if [[ -n "$warns" ]]; then
            warn "Compose resolved, but these variables are NOT set in $ENV_FILE (they resolve empty):"
            echo "$warns" | sed 's/^/    /'
        fi
        info "Tip: grep it for leftover '\${' to catch unresolved variables."
    else
        error "Compose file failed to resolve — actual error:"; cat /tmp/compose_err.log
    fi
}

# One-screen readiness check — "am I ready to deploy?" Aggregates the individual
# diagnostics (daemon, compose resolves, .env covers required vars, services
# found, and in private mode: registry reachable + images resolve to it) into a
# single green/red list, so a newcomer doesn't have to hunt through Setup.
doctor() {
    require_project
    local OK="${C_GREEN}OK  ${C_RESET}" WARN="${C_YELLOW}WARN${C_RESET}" FAIL="${C_RED}FAIL${C_RESET}"
    local issues=0
    echo "READINESS CHECK  ($ENVIRONMENT / $NETWORK_MODE)"
    echo "--------------------------------------------------------"

    # 1) Docker daemon
    if docker info >/dev/null 2>&1; then
        printf "  [%b] %s\n" "$OK" "Docker daemon reachable"
    else
        printf "  [%b] %s\n" "$FAIL" "Docker daemon NOT reachable — start Docker Desktop / the service"; issues=$((issues+1))
    fi

    # 2) Compose selected + resolves
    if [[ -n "$COMPOSE_FILE" && -f "$COMPOSE_FILE" ]]; then
        if dc --env-file "$ENV_FILE" config >/dev/null 2>&1; then
            printf "  [%b] %s\n" "$OK" "Compose resolves: $COMPOSE_FILE"
        else
            printf "  [%b] %s\n" "$FAIL" "Compose FAILS to resolve — Setup > Validate Compose Config"; issues=$((issues+1))
        fi
    else
        printf "  [%b] %s\n" "$FAIL" "No compose file selected — Setup > (Re)select Compose Project"; issues=$((issues+1))
    fi

    # 3) .env present + required (no-default) vars covered
    if [[ -f "$ENV_FILE" ]]; then
        local required missing=() n
        required=$(grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*\}' "$COMPOSE_FILE" 2>/dev/null | sed -E 's/^\$\{|\}$//g' | sort -u)
        while IFS= read -r n; do [[ -z "$n" ]] && continue; [[ -n "${!n:-}" ]] && continue; grep -qE "^[[:space:]]*$n=" "$ENV_FILE" || missing+=("$n"); done <<< "$required"
        if [[ ${#missing[@]} -eq 0 ]]; then
            printf "  [%b] %s\n" "$OK" "$ENV_FILE covers required vars"
        else
            printf "  [%b] %s\n" "$WARN" ".env missing ${#missing[@]} required var(s): ${missing[*]} — Environment menu"; issues=$((issues+1))
        fi
    else
        printf "  [%b] %s\n" "$FAIL" "$ENV_FILE missing — Environment menu"; issues=$((issues+1))
    fi

    # 4) services discovered
    local svc_count; svc_count=$(get_services 2>/dev/null | grep -c .)
    if [[ "$svc_count" -gt 0 ]]; then
        printf "  [%b] %s\n" "$OK" "$svc_count service(s) discovered"
    else
        printf "  [%b] %s\n" "$FAIL" "No services found in compose"; issues=$((issues+1))
    fi

    # 5) private-mode: registry reachable + pull sources correct
    if [[ "$NETWORK_MODE" == "private" ]]; then
        if [[ -n "${REGISTRY_URL:-}" ]]; then
            if registry_get "/v2/_catalog" >/dev/null 2>&1; then
                printf "  [%b] %s\n" "$OK" "Registry reachable: $REGISTRY_URL"
            else
                printf "  [%b] %s\n" "$WARN" "Registry $REGISTRY_URL not reachable/authed — Registry > Test Connectivity"; issues=$((issues+1))
            fi
            local off=() svc ref
            while IFS= read -r svc; do
                [[ -z "$svc" ]] && continue
                ref=$(get_service_image "$svc"); [[ -z "$ref" ]] && continue
                [[ "$ref" == "$REGISTRY_URL/"* ]] || off+=("$svc")
            done < <(get_services)
            if [[ ${#off[@]} -eq 0 ]]; then
                printf "  [%b] %s\n" "$OK" "All images resolve to the registry"
            else
                printf "  [%b] %s\n" "$WARN" "${#off[@]} service(s) resolve to Hub: ${off[*]} — Registry > Show Pull Sources"; issues=$((issues+1))
            fi
        else
            printf "  [%b] %s\n" "$FAIL" "Private mode but REGISTRY_URL unset — Setup > Configure Registry Credentials"; issues=$((issues+1))
        fi
    else
        printf "  [%b] %s\n" "$OK" "Open mode — builds enabled, pulls from Docker Hub"
    fi

    echo "--------------------------------------------------------"
    [[ $issues -eq 0 ]] && success "Ready — all checks passed." || warn "$issues item(s) need attention (see above)."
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

# Test whether a TCP port is reachable, trying several tools in order so it
# still works in subnets that block ping/raw TCP (or where bash lacks /dev/tcp)
# but DO allow telnet. First tool that connects wins. Sets PORT_METHOD to the
# tool that succeeded. Returns 0 = open, 1 = closed/unreachable.
port_open() {
    local host="$1" port="$2" t="${3:-5}"
    # 1) netcat — cleanest, native timeout
    if command -v nc >/dev/null 2>&1 && nc -z -w "$t" "$host" "$port" >/dev/null 2>&1; then
        PORT_METHOD="nc"; return 0
    fi
    # 2) telnet — works where ping/nc are blocked but telnet is allowed.
    #    Feed a quit + timeout the inevitable hang; match the connect banner.
    if command -v telnet >/dev/null 2>&1; then
        if ( printf 'quit\n'; sleep 1 ) | timeout "$t" telnet "$host" "$port" 2>&1 \
             | grep -qiE 'connected to|escape character'; then
            PORT_METHOD="telnet"; return 0
        fi
    fi
    # 3) bash /dev/tcp — when the shell supports it (not all Windows/minimal builds)
    if timeout "$t" bash -c "exec 3<>/dev/tcp/$host/$port" 2>/dev/null; then
        PORT_METHOD="/dev/tcp"; return 0
    fi
    # 4) curl telnet:// — last-resort, present almost everywhere
    if command -v curl >/dev/null 2>&1 && curl -s --connect-timeout "$t" "telnet://${host}:${port}" >/dev/null 2>&1; then
        PORT_METHOD="curl"; return 0
    fi
    return 1
}

# Resolve a hostname without relying on ICMP/getent (both often unavailable in
# locked-down subnets / on Windows). IPs count as resolved.
dns_resolves() {
    local host="$1"
    [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && return 0
    getent hosts  "$host" >/dev/null 2>&1 && return 0
    nslookup      "$host" >/dev/null 2>&1 && return 0
    host          "$host" >/dev/null 2>&1 && return 0
    return 1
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
    info "Running connectivity checks from $TARGETS_FILE ..."
    info "Port probe order: nc -> telnet -> /dev/tcp -> curl (first available that connects)."
    echo ""
    printf "%-18s %-24s %-6s %-6s %-6s %-9s %-8s\n" "NAME" "HOST" "PORT" "DNS" "PORT?" "VIA" "HTTP"
    echo "----------------------------------------------------------------------------------"
    PORT_METHOD=""
    while IFS=',' read -r name host port path; do
        [[ -z "$name" || "$name" == \#* ]] && continue
        name=$(echo "$name" | xargs); host=$(echo "$host" | xargs)
        port=$(echo "$port" | xargs); path=$(echo "$path" | xargs)
        local dns_result="FAIL"; dns_resolves "$host" && dns_result="OK"
        local tcp_result="FAIL" via="-"
        PORT_METHOD=""
        if port_open "$host" "$port" 5; then tcp_result="OK"; via="$PORT_METHOD"; fi
        local http_result="SKIP"
        if [[ "$tcp_result" == "OK" && -n "$path" ]]; then
            local code; code=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 8 "https://${host}:${port}${path}" 2>/dev/null || echo "000")
            [[ "$code" == "000" ]] && http_result="TIMEOUT" || http_result="$code"
        fi
        local color="$C_GREEN"
        [[ "$dns_result" == "FAIL" || "$tcp_result" == "FAIL" || "$http_result" == "TIMEOUT" ]] && color="$C_RED"
        printf "${color}%-18s %-24s %-6s %-6s %-6s %-9s %-8s${C_RESET}\n" "$name" "$host" "$port" "$dns_result" "$tcp_result" "$via" "$http_result"
    done < "$TARGETS_FILE"
    echo ""
    info "PORT? = TCP reachability (VIA shows which tool connected). A 'FAIL' with"
    info "telnet available usually means the port is genuinely blocked, not a tool gap."
}

_ensure_targets_file() {
    [[ -f "$TARGETS_FILE" ]] || printf '# name,host,port,path (path optional — blank = TCP-only check)\n' > "$TARGETS_FILE"
}

# Guided add — asks for each field, validates, and appends a correctly-formatted
# line so you never hand-edit the CSV (no syntax slips).
connectivity_add_target() {
    _ensure_targets_file
    local name host port path
    read -rp "Name/label (e.g. cams-api): " name; name=$(echo "$name" | tr -d ',' | xargs)
    [[ -z "$name" ]] && { error "Name is required."; return 1; }
    read -rp "Host — IP or DNS (e.g. api.example.com): " host; host=$(echo "$host" | tr -d ', ')
    [[ -z "$host" ]] && { error "Host is required."; return 1; }
    read -rp "Port (e.g. 443): " port; port=$(echo "$port" | tr -cd '0-9')
    { [[ -z "$port" ]] || (( port < 1 || port > 65535 )); } && { error "Port must be a number 1-65535."; return 1; }
    read -rp "HTTPS path (optional; blank = TCP-only, e.g. /health): " path; path=$(echo "$path" | tr -d ',' | xargs)
    [[ -n "$path" && "$path" != /* ]] && path="/$path"
    printf '%s,%s,%s,%s\n' "$name" "$host" "$port" "$path" >> "$TARGETS_FILE"
    success "Added: $name,$host,$port,${path:-<TCP-only>}"
    confirm "Run the connectivity check now?" && connectivity_check
}

connectivity_list_targets() {
    [[ -f "$TARGETS_FILE" ]] || { warn "No targets file yet ($TARGETS_FILE)."; return; }
    local rows; rows=$(grep -vE '^\s*(#|$)' "$TARGETS_FILE")
    [[ -z "$rows" ]] && { info "No targets added yet."; return; }
    echo "CONFIGURED TARGETS (name,host,port,path):"; echo "$rows" | nl -w2 -s'. '
}

menu_connectivity() {
    while true; do
        banner
        echo "CONNECTIVITY CHECK — targets: $TARGETS_FILE"
        echo "--------------------------------------------------------"
        echo "Tests DNS + TCP (+ HTTPS if a path is given) to hosts you list"
        echo "(partner APIs, DB server, registry, etc.). Add via 2 — no manual"
        echo "file editing needed."
        echo "--------------------------------------------------------"
        echo "1. Run Check"
        echo "2. Add Target (guided)"
        echo "3. List Targets"
        echo "4. Edit File (manual)"
        echo "0. Back"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) connectivity_check ;;
            2) connectivity_add_target ;;
            3) connectivity_list_targets ;;
            4) _ensure_targets_file; "${EDITOR:-nano}" "$TARGETS_FILE" ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

menu_setup() {
    while true; do
        banner
        echo "SETUP & DIAGNOSTICS"
        echo "--------------------------------------------------------"
        echo "Run before deploying, or when something isn't working."
        echo "Option 4 sets network mode (open/private) + label — it drives the"
        echo "registry, whether builds run, and which compose file is used."
        echo "--------------------------------------------------------"
        echo "1. Readiness Check (Doctor)       am I ready to deploy? — start here"
        echo "2. Check Prerequisites            docker · compose · jq · project"
        echo "3. Validate Compose Config        resolve compose + .env"
        echo "4. Check SSL Certificate Expiry"
        echo "5. Switch Network Mode / Label    now: $NETWORK_MODE / $ENVIRONMENT"
        echo "6. Connectivity (run / add / list)  guided — no manual file edit"
        echo "7. (Re)select Compose Project     if auto-detection guessed wrong"
        echo "8. Configure Registry Credentials Hub · internal · push target"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) doctor ;;
            2) check_prerequisites ;;
            3) compose_validate ;;
            4) ssl_check_expiry ;;
            5) set_context ;;
            6) menu_connectivity ;;
            7) discover_compose_file ;;
            8) configure_registry_credentials ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}


# --- Build & Push ---
get_version() {
    read -rp "Version tag [latest]: " VERSION
    VERSION=${VERSION:-latest}
}

version_history_file() { echo "$PROJECT_DIR/.deploy-version-history.tsv"; }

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

record_deployed_version() {
    local tag="$1" note="${2:-deploy}"
    local hist; hist=$(version_history_file)
    printf "%s\t%s\t%s\t%s\n" "$(date '+%Y-%m-%d %H:%M:%S')" "$ENVIRONMENT" "$tag" "$note" >> "$hist"
    audit "DEPLOY" "tag=$tag action=$note"
}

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

use_dev_compose_for_build() {
    if [[ "$NETWORK_MODE" != "open" ]]; then
        error "Build only runs on the OPEN network — private hosts ship pre-built images. Switch mode in Setup > Switch Network Mode."
        return 1
    fi
    local dev_file="./docker-compose.dev.yml"
    if [[ ! -f "$dev_file" ]]; then
        error "docker-compose.dev.yml not found — cannot build. (Expected at $dev_file)"
        return 1
    fi
    _SAVED_COMPOSE_FILE="$COMPOSE_FILE"
    _SAVED_PROJECT_DIR="$PROJECT_DIR"
    COMPOSE_FILE="$dev_file"
    PROJECT_DIR=$(cd "$(dirname "$dev_file")" && pwd)

    local envopt=(); [[ -f "$PROJECT_DIR/.env" ]] && envopt=(--env-file "$PROJECT_DIR/.env")
    local err
    if ! err=$(docker compose -f "$COMPOSE_FILE" --project-directory "$PROJECT_DIR" "${envopt[@]}" config -q 2>&1); then
        error "Compose did not resolve — cannot read build info. Actual error:"
        printf '%s\n' "$err" | grep -viE 'variable is not set|Defaulting to a blank|attribute .version. is obsolete' | sed 's/^/    /' | tail -8
        warn "Common causes: missing .env next to the compose · a build-context"
        warn "folder that doesn't exist · a YAML error (e.g. an anchor like *timezone"
        warn "used but not defined with &timezone in THIS file)."
        restore_compose_context
        return 1
    fi
}

restore_compose_context() {
    [[ -n "${_SAVED_COMPOSE_FILE:-}" ]] && COMPOSE_FILE="$_SAVED_COMPOSE_FILE"
    [[ -n "${_SAVED_PROJECT_DIR:-}" ]] && PROJECT_DIR="$_SAVED_PROJECT_DIR"
    unset _SAVED_COMPOSE_FILE _SAVED_PROJECT_DIR
}

get_build_context_dockerfile_for() {
    local svc="$1"
    if command -v jq >/dev/null 2>&1; then
        docker compose -f "$COMPOSE_FILE" config --format json 2>/dev/null \
            | jq -r --arg s "$svc" 'if .services[$s].build then (.services[$s].build.context + "\t" + (.services[$s].build.dockerfile // "Dockerfile")) else empty end'
    else
        docker compose -f "$COMPOSE_FILE" config 2>/dev/null | awk -v target="$svc" '
            /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { svc = $1; gsub(":", "", svc) }
            svc == target && /context:/    { line=$0; sub(/^[ \t]*context:[ \t]*/,"",line); ctx=line }
            svc == target && /dockerfile:/ { line=$0; sub(/^[ \t]*dockerfile:[ \t]*/,"",line); df=line }
            END { if (ctx != "") print ctx "\t" (df != "" ? df : "Dockerfile") }
        '
    fi
}

build_service_raw() {
    local svc="$1" tag="$2"
    local ctx_df; ctx_df=$(get_build_context_dockerfile_for "$svc")
    if [[ -z "$ctx_df" ]]; then
        info "$svc is image-only (no 'build:' key) — nothing to build, uses its published image."
        return 2
    fi
    local ctx="${ctx_df%%$'\t'*}"
    local dockerfile="${ctx_df##*$'\t'}"

    if command -v cygpath >/dev/null 2>&1; then
        ctx=$(cygpath -u "$ctx" 2>/dev/null || echo "$ctx")
    fi

    if [[ ! -d "$ctx" ]]; then
        error "$svc: build context folder does not exist: $ctx"
        return 1
    fi

    local ref; ref=$(get_service_image "$svc")
    if [[ -z "$ref" ]]; then
        error "$svc: no image: reference resolved from compose — cannot tag the build."
        return 1
    fi
    local base_ref="${ref%%:*}"
    local new_ref="${base_ref}:${tag}"

    info "Building $svc"
    info "  context:    $ctx"
    info "  dockerfile: $dockerfile"
    info "  tag:        $new_ref"
    if ( cd "$ctx" && docker build -f "$dockerfile" -t "$new_ref" . ); then
        return 0
    else
        return 1
    fi
}


# --- Build/Push service pickers (Enter = all) — reuse the list-capable engines ---

# Prompt services (Enter = all) and build them.
build_services() {
    local sel=(); mapfile -t sel < <(pick_services) || return 1
    [[ ${#sel[@]} -eq 0 ]] && { error "Nothing selected."; return 1; }
    build_all "${sel[@]}"
}

# Prompt services (Enter = all) and push their already-built images (no rebuild).
push_services() {
    use_dev_compose_for_build || return 1
    local sel=(); mapfile -t sel < <(pick_services) || { restore_compose_context; return 1; }
    [[ ${#sel[@]} -eq 0 ]] && { error "Nothing selected."; restore_compose_context; return 1; }
    get_version
    open_run_log "push"
    push_built_services "${sel[@]}"
    local rc=$?
    restore_compose_context; RUN_LOG=""
    [[ $rc -eq 0 ]] && success "Push complete (tag: $VERSION)." || error "Some pushes failed — see summary above."
}

# Prompt services (Enter = all) and bundle their images for offline transfer.
save_images_bundle() {
    require_project
    local sel=(); mapfile -t sel < <(pick_services) || return 1
    [[ ${#sel[@]} -eq 0 ]] && { error "Nothing selected."; return 1; }
    save_all_images "${sel[@]}"     # bundles just the chosen services (all on Enter)
}

# Load one or more saved single-image tars (multi-select from images/singles/).
load_selected_tars() {
    require_project
    _collect_archives single
    [[ ${#ARCHIVES[@]} -eq 0 ]] && { warn "No single image tars in $SINGLE_DIR."; return; }
    echo "Select tar(s) to load — e.g. '1 3', '2-4', or 'all':"
    local i=1 f; for f in "${ARCHIVES[@]}"; do echo "  $i. $(basename "$f")"; i=$((i + 1)); done
    local input; read -rp "Selection: " input
    [[ -z "$input" ]] && { info "Nothing selected."; return; }
    local pick=() tok j
    if [[ "$input" =~ ^[Aa]([Ll][Ll])?$ ]]; then
        pick=("${ARCHIVES[@]}")
    else
        for tok in ${input//,/ }; do
            if [[ "$tok" =~ ^[0-9]+-[0-9]+$ ]]; then
                for ((j=${tok%-*}; j<=${tok#*-}; j++)); do (( j>=1 && j<=${#ARCHIVES[@]} )) && pick+=("${ARCHIVES[$((j-1))]}"); done
            elif [[ "$tok" =~ ^[0-9]+$ ]]; then
                (( tok>=1 && tok<=${#ARCHIVES[@]} )) && pick+=("${ARCHIVES[$((tok-1))]}")
            fi
        done
    fi
    [[ ${#pick[@]} -eq 0 ]] && { error "No valid selection."; return 1; }
    local loaded=0
    for f in "${pick[@]}"; do
        info "Loading $(basename "$f")..."
        if gunzip -c "$f" | docker load; then loaded=$((loaded + 1)); else warn "failed: $(basename "$f")"; fi
    done
    success "Loaded $loaded of ${#pick[@]} tar(s)."
}

# build_all [svc...] — builds the given services, or ALL if none passed.
build_all() {
    use_dev_compose_for_build || return 1
    local svcs=("$@")
    if [[ ${#svcs[@]} -eq 0 ]]; then
        local s; while IFS= read -r s; do [[ -n "$s" ]] && svcs+=("$s"); done < <(get_services)
    fi
    get_version
    local own_log=0
    [[ -z "$RUN_LOG" ]] && { open_run_log "build"; own_log=1; }
    logboth "Building ${#svcs[@]} service(s) (tag: $VERSION) from $COMPOSE_FILE"
    echo "--------------------------------------------------------"
    local built=() skipped=() failed=() svc
    for svc in "${svcs[@]}"; do
        [[ -z "$svc" ]] && continue
        build_service_raw "$svc" "$VERSION"
        case $? in
            0) built+=("$svc");   logboth "[$svc] BUILT ${C_GREEN}OK${C_RESET} (tag: $VERSION)" ;;
            2) skipped+=("$svc"); logboth "[$svc] skipped (image-only, nothing to build)" ;;
            *) failed+=("$svc");  logboth "[$svc] ${C_RED}BUILD FAILED${C_RESET}" ;;
        esac
    done
    echo "--------------------------------------------------------"
    logboth "BUILD SUMMARY (tag: $VERSION)"
    logboth "  built:   ${built[*]:-none}"
    logboth "  skipped: ${skipped[*]:-none}"
    logboth "  failed:  ${failed[*]:-none}"
    [[ ${#failed[@]} -eq 0 ]] && success "Build complete (tag: $VERSION)." || error "Failed: ${failed[*]}"
    [[ -n "$RUN_LOG" ]] && info "Log: $RUN_LOG"
    restore_compose_context
    [[ $own_log -eq 1 ]] && RUN_LOG=""
}

push_built_services() {
    local svcs=("$@")
    [[ ${#svcs[@]} -eq 0 ]] && { warn "No services to push."; return 0; }
    docker_login_check
    local targets=(); while IFS= read -r t; do targets+=("$t"); done < <(resolve_push_targets)
    local usable=()
    for t in "${targets[@]}"; do
        if registry_login "$t"; then usable+=("$t"); logboth "[login] $t ${C_GREEN}OK${C_RESET}"
        else logboth "[login] $t ${C_RED}FAILED${C_RESET} — skipping this target"; fi
    done
    [[ ${#usable[@]} -eq 0 ]] && { error "No usable push target — nothing pushed."; return 1; }
    logboth "Pushing — targets: ${usable[*]} | tag: $VERSION"
    echo "--------------------------------------------------------"

    local pushed=() skipped=() failed=()
    for svc in "${svcs[@]}"; do
        [[ -z "$svc" ]] && continue
        local ref; ref=$(get_service_image "$svc")
        if [[ -z "$ref" ]]; then logboth "[$svc] skip — no image: in compose"; skipped+=("$svc"); continue; fi
        local base="${ref%%:*}"
        local built_ref="${base}:${VERSION}"
        if ! docker image inspect "$built_ref" >/dev/null 2>&1; then
            logboth "[$svc] ${C_YELLOW}skip${C_RESET} — $built_ref not built locally (build first)"
            skipped+=("$svc"); continue
        fi
        local short="${base##*/}"
        for t in "${usable[@]}"; do
            local target_ref
            [[ "$t" == "hub" ]] && target_ref="$DOCKER_USERNAME/$short:$VERSION" || target_ref="$REGISTRY_URL/$short:$VERSION"
            logboth "[$svc] tag $built_ref -> $target_ref"
            if ! docker tag "$built_ref" "$target_ref"; then
                logboth "[$svc] ${C_RED}TAG FAILED${C_RESET} ($t)"; failed+=("$svc:$t"); continue
            fi
            logboth "[$svc] pushing to $t ($target_ref) ..."
            if docker push "$target_ref"; then
                logboth "[$svc] ${C_GREEN}PUSHED${C_RESET} -> $t"; pushed+=("$svc:$t")
            else
                logboth "[$svc] ${C_RED}PUSH FAILED${C_RESET} -> $t"; failed+=("$svc:$t")
            fi
        done
    done

    echo "--------------------------------------------------------"
    logboth "PUSH SUMMARY (tag: $VERSION)"
    logboth "  pushed:  ${pushed[*]:-none}"
    logboth "  skipped: ${skipped[*]:-none}"
    logboth "  failed:  ${failed[*]:-none}"
    audit "PUSH" "tag=$VERSION pushed=${pushed[*]:-none} failed=${failed[*]:-none}"
    [[ ${#failed[@]} -eq 0 ]]
}

# Build then push (Enter = all). Selection captured up front (names match across
# compose files); build_all + push_built_services each handle the dev-compose swap.
build_and_push() {
    require_project
    local sel=(); mapfile -t sel < <(pick_services) || return 1
    [[ ${#sel[@]} -eq 0 ]] && { error "Nothing selected."; return 1; }
    open_run_log "build-push"
    build_all "${sel[@]}"
    use_dev_compose_for_build || { RUN_LOG=""; return 1; }
    push_built_services "${sel[@]}"
    local rc=$?
    restore_compose_context
    [[ $rc -eq 0 ]] && success "Build & Push completed (tag: $VERSION)." || error "Some pushes failed — see summary above."
    [[ -n "$RUN_LOG" ]] && info "Full log: $RUN_LOG"
    RUN_LOG=""
}

ensure_dev_for_combo() {
    if [[ "$NETWORK_MODE" != "open" ]]; then
        warn "Build & Deploy only makes sense on the OPEN network (private uses pre-built images)."
        confirm "Switch to open network now and continue?" || return 1
        NETWORK_MODE="open"; discover_compose_file
        [[ "$NETWORK_MODE" != "open" ]] && { error "Still not on open network — aborting."; return 1; }
    fi
    return 0
}

# Build then start in one step (Enter = all). Open-network inner loop.
build_and_deploy() {
    require_project
    ensure_dev_for_combo || return 1
    local sel=(); mapfile -t sel < <(pick_services) || return 1
    [[ ${#sel[@]} -eq 0 ]] && { error "Nothing selected."; return 1; }
    get_version
    info "Building (tag: $VERSION) and deploying: ${sel[*]}"
    local failed=() svc
    for svc in "${sel[@]}"; do
        build_service_raw "$svc" "$VERSION"
        [[ $? -eq 1 ]] && failed+=("$svc")
    done
    if [[ ${#failed[@]} -gt 0 ]]; then
        error "Build failed for: ${failed[*]} — not deploying."
        return 1
    fi
    TAG="$VERSION" dc up -d --force-recreate "${sel[@]}" && success "Built & deployed: ${sel[*]}" || error "Deploy failed."
}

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
        echo "BUILD & PUSH  (open network only)"
        echo "--------------------------------------------------------"
        echo "Always builds from docker-compose.dev.yml. Each action prompts for"
        echo "services — press Enter to select ALL. Push sends already-built images"
        echo "(no rebuild); Build & Deploy builds AND starts. Verify contexts with 5."
        echo "--------------------------------------------------------"
        echo "1. Build                build service(s) (Enter = all)"
        echo "2. Push                 push already-built image(s), no rebuild"
        echo "3. Build & Push         build then push (logged)"
        echo "4. Build & Deploy       build then start (open-network inner loop)"
        echo "5. Show Build Contexts  verify folders before building"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) build_services ;;
            2) push_services ;;
            3) build_and_push ;;
            4) build_and_deploy ;;
            5) show_build_contexts ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}


# --- Registry ---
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
    if [[ -n "$user" ]] && grep -q "${host:-index.docker.io}" "$HOME/.docker/config.json" 2>/dev/null; then
        return 0   # already authenticated to this specific registry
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

# Emit KEY='value' with the value SINGLE-quoted so sourcing the config never
# expands $, backticks, $( ), spaces, etc. (double-quoting did — a $ in a password
# broke startup and could even execute code). Only a literal ' needs escaping:
# close-quote, escaped-quote, reopen  ->  '\''
_conf_kv() {   # $1=key  $2=value
    local v="${2//\'/\'\\\'\'}"
    printf "%s='%s'\n" "$1" "$v"
}

save_all_registry_config() {
    {
        [[ -n "${DOCKER_USERNAME:-}" ]]      && _conf_kv DOCKER_USERNAME   "$DOCKER_USERNAME"
        [[ -n "${DOCKER_PASSWORD:-}" ]]      && _conf_kv DOCKER_PASSWORD   "$DOCKER_PASSWORD"
        [[ -n "${REGISTRY_URL:-}" ]]         && _conf_kv REGISTRY_URL      "$REGISTRY_URL"
        [[ -n "${REGISTRY_USERNAME:-}" ]]    && _conf_kv REGISTRY_USERNAME "$REGISTRY_USERNAME"
        [[ -n "${REGISTRY_PASSWORD:-}" ]]    && _conf_kv REGISTRY_PASSWORD "$REGISTRY_PASSWORD"
        [[ -n "${PUSH_TARGET:-}" ]]          && _conf_kv PUSH_TARGET       "$PUSH_TARGET"
        [[ -n "${NETWORK_MODE:-}" ]]         && _conf_kv NETWORK_MODE      "$NETWORK_MODE"
        [[ -n "${ENVIRONMENT:-}" ]]          && _conf_kv DEPLOY_ENV        "$ENVIRONMENT"
        [[ -n "${COMPOSE_FILE_OPEN:-}" ]]    && _conf_kv COMPOSE_FILE_OPEN    "$COMPOSE_FILE_OPEN"
        [[ -n "${COMPOSE_FILE_PRIVATE:-}" ]] && _conf_kv COMPOSE_FILE_PRIVATE "$COMPOSE_FILE_PRIVATE"
    } > "$CREDENTIALS_FILE"
    chmod 600 "$CREDENTIALS_FILE" 2>/dev/null
    success "Saved to $CREDENTIALS_FILE (mode 600)."
}

docker_login_check() {
    if [[ "$NETWORK_MODE" == "private" ]]; then
        registry_login internal
    else
        registry_login hub
    fi
}

# The registry a pull actually hits is decided by the compose image NAME, not by
# NETWORK_MODE (that only picks the login). In private mode, warn (non-fatal) if
# any service image would resolve to Docker Hub instead of the internal registry
# — the classic "private pull silently went to Hub" trap. See Registry > Show
# Pull Sources for the full table.
pull_source_check() {
    [[ "$NETWORK_MODE" == "private" ]] || return 0
    if [[ -z "${REGISTRY_URL:-}" ]]; then
        warn "Private mode but REGISTRY_URL is not set — Setup > Configure Registry Credentials."
        return 0
    fi
    local svc ref off=()
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        ref=$(get_service_image "$svc"); [[ -z "$ref" ]] && continue
        [[ "$ref" == "$REGISTRY_URL/"* ]] || off+=("$svc -> $ref")
    done < <(get_services)
    if [[ ${#off[@]} -gt 0 ]]; then
        warn "These services do NOT resolve to the internal registry ($REGISTRY_URL) — they will pull from Docker Hub:"
        printf '    %s\n' "${off[@]}"
        warn "Fix the private docker-compose.yml image refs to \${REGISTRY_URL}/p9ekyc-*:\${TAG:-latest} (Registry > Show Pull Sources)."
    fi
    return 0
}

# Per-service table: where does each image resolve FROM (Registry / Hub / Other)?
show_pull_sources() {
    require_project
    echo "PULL SOURCES — where each service's image resolves FROM"
    echo "  Network mode: $NETWORK_MODE    Registry: ${REGISTRY_URL:-<not set>}"
    echo "--------------------------------------------------------"
    printf "%-16s %-42s %-10s\n" "SERVICE" "IMAGE REF" "SOURCE"
    echo "--------------------------------------------------------"
    local svc ref src
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        ref=$(get_service_image "$svc"); [[ -z "$ref" ]] && continue
        local host="${ref%%/*}"
        if [[ -n "${REGISTRY_URL:-}" && "$ref" == "$REGISTRY_URL/"* ]]; then
            src="${C_GREEN}Registry${C_RESET}"
        elif [[ "$ref" == */*/* || ( "$ref" == */* && "$host" == *[.:]* ) ]]; then
            src="${C_YELLOW}Other${C_RESET}"
        else
            src="${C_RED}Docker Hub${C_RESET}"
        fi
        printf "%-16s %-42s %b\n" "$svc" "$ref" "$src"
    done < <(get_services)
    echo ""
    if [[ "$NETWORK_MODE" == "private" ]]; then
        info "In private mode every app image should read 'Registry'. If any show 'Docker Hub',"
        info "update the private docker-compose.yml refs to \${REGISTRY_URL}/p9ekyc-*:\${TAG:-latest}."
    fi
}

configure_registry_credentials() {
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

resolve_push_targets() {
    local pt="${PUSH_TARGET:-}"
    [[ -z "$pt" ]] && { [[ "$NETWORK_MODE" == "private" ]] && pt="internal" || pt="hub"; }
    case "$pt" in
        hub)      echo "hub" ;;
        internal) echo "internal" ;;
        both)     echo "hub"; echo "internal" ;;
        *)        echo "hub" ;;
    esac
}


# --- Release Management ---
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

    echo "Promoting the currently BUILT (local) open-network images to a new $target_env"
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
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        local source_ref; source_ref=$(get_service_image "$svc")
        if [[ -z "$source_ref" ]] || ! docker image inspect "$source_ref" >/dev/null 2>&1; then
            warn "$svc: no local dev build found — run Build first. Skipped."
            continue
        fi
        local short="${source_ref%%:*}"; short="${short##*/}"
        for t in "${usable_targets[@]}"; do
            local new_ref
            [[ "$t" == "hub" ]] && new_ref="$DOCKER_USERNAME/$short:$new_tag" || new_ref="$REGISTRY_URL/$short:$new_tag"
            docker tag "$source_ref" "$new_ref"
            info "Pushing $new_ref ..."
            docker push "$new_ref" && success "$svc -> $new_ref" || failed+=("$svc:$t")
        done
    done < <(get_services)

    COMPOSE_FILE="$saved_compose"; PROJECT_DIR="$saved_dir"

    echo ""
    if [[ ${#failed[@]} -eq 0 ]]; then
        record_deployed_version "$new_tag" "promoted from dev"
        success "Promoted as '$new_tag' and recorded for $target_env."
        if confirm "Deploy '$new_tag' to $target_env now?"; then
            discover_compose_file
            TAG="$new_tag" dc --env-file "$ENV_FILE" up -d \
                && { record_deployed_version "$new_tag" "deploy-after-promote"; success "Deployed $new_tag to $target_env."; } \
                || error "Deploy failed after promote — image is pushed, deploy manually when ready."
        fi
    else
        error "Some pushes failed (${failed[*]}) — NOT recording this as promoted. Fix and retry."
    fi
    ENVIRONMENT="$saved_env"
    [[ "$ENVIRONMENT" != "$target_env" ]] && discover_compose_file
}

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
    docker_login_check
    TAG="$target_tag" dc --env-file "$ENV_FILE" pull \
        && TAG="$target_tag" dc --env-file "$ENV_FILE" up -d --force-recreate --remove-orphans \
        && { record_deployed_version "$target_tag" "rollback"; success "Rolled back $ENVIRONMENT to $target_tag."; } \
        || error "Rollback failed."
}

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
        echo "RELEASE MANAGEMENT ($ENVIRONMENT)"
        echo "--------------------------------------------------------"
        echo "Avoids the 'latest' trap: every deploy gets a real version and"
        echo "is recorded, so you always know what's running and can revert."
        echo "--------------------------------------------------------"
        echo "1. Promote Build to Production   ship a tested build as a version"
        echo "2. Rollback to Previous Version  redeploy any recorded version"
        echo "3. Show Deployed Versions        ground truth: what's running now"
        echo "4. Show Version History          every deploy/promote/rollback"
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
    get_version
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
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        local source_ref; source_ref=$(get_service_image "$svc")
        [[ -z "$source_ref" ]] && { warn "$svc has no image reference — skipped."; continue; }
        local short="${source_ref##*/}"
        for t in "${usable_targets[@]}"; do
            local target_ref
            [[ "$t" == "hub" ]] && target_ref="$DOCKER_USERNAME/$short" || target_ref="$REGISTRY_URL/$short"
            docker tag "$source_ref" "$target_ref" 2>/dev/null
            info "Pushing $target_ref ..."
            docker push "$target_ref" && success "$svc -> $t" || failed+=("$svc:$t")
        done
    done < <(get_services)
    echo ""
    [[ ${#failed[@]} -eq 0 ]] && success "All images pushed to: ${usable_targets[*]}" || error "Failed: ${failed[*]}"
    audit "PUSH" "targets=${usable_targets[*]} tag=$VERSION result=$([[ ${#failed[@]} -eq 0 ]] && echo ok || echo "fail(${failed[*]})")"
}

pull_images() {
    require_project
    pull_source_check
    docker_login_check
    dc pull
}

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

    # Sync's SOURCE is always Docker Hub, derived independently of what the
    # compose file names — the private compose now references
    # ${REGISTRY_URL}/... (the DESTINATION), so we must NOT pull from that.
    # App images (p9ekyc-*) live under the Hub owner ($DOCKER_USERNAME); base
    # images (postgres/minio/nginx) don't — those go via Registry > Mirror.
    if [[ -z "${DOCKER_USERNAME:-}" ]]; then
        error "DOCKER_USERNAME not set — Setup > Configure Registry Credentials (needed to build the Hub source ref)."
        return 1
    fi
    local failed=() skipped=()
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        local ref; ref=$(get_service_image "$svc")
        [[ -z "$ref" ]] && { warn "$svc has no image reference — skipped."; continue; }
        local repo="${ref##*/}"          # strip any registry/owner prefix -> name[:tag]
        local name="${repo%%:*}"         # name without tag
        local tag="latest"; [[ "$repo" == *:* ]] && tag="${repo##*:}"
        if [[ "$name" != p9ekyc-* ]]; then
            warn "$svc ($name) is a base image, not under $DOCKER_USERNAME — skipped. Use Registry > Mirror an Image for it."
            skipped+=("$svc"); continue
        fi
        local hub_ref="${DOCKER_USERNAME}/${name}:${tag}"
        local new_ref="${target_registry}/${name}:${tag}"

        info "Pulling $hub_ref from Docker Hub ..."
        if ! docker pull "$hub_ref"; then
            error "$hub_ref not available on Hub — skipped."
            failed+=("$svc")
            continue
        fi

        docker tag "$hub_ref" "$new_ref"
        info "Pushing $new_ref ..."
        docker push "$new_ref" && success "$svc synced -> $new_ref" || { error "$svc push failed."; failed+=("$svc"); }
    done < <(get_services)

    echo ""
    [[ ${#failed[@]} -eq 0 ]] && success "All app images synced to $target_registry." || error "Failed: ${failed[*]}"
    [[ ${#skipped[@]} -gt 0 ]] && info "Skipped base images (mirror separately): ${skipped[*]}"

    if [[ -z "${REGISTRY_URL:-}" ]]; then
        echo ""
        warn "This registry isn't saved yet — run Setup > Configure Registry Credentials"
        warn "so future Push/Pull/Sync commands use it automatically."
    fi
}

mirror_image() {
    local target="${REGISTRY_URL:-}"
    if [[ -z "$target" ]]; then
        read -rp "Internal registry URL (e.g. 10.204.30.X:5000): " target
        [[ -z "$target" ]] && { error "Registry URL required."; return 1; }
    fi

    # Offer the images THIS compose references so you pick instead of typing.
    # The Hub source is the ref minus any internal-registry prefix (we mirror
    # FROM Hub, not from the registry).
    require_project
    local refs=() svc ref hubref seen=","
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        ref=$(get_service_image "$svc"); [[ -z "$ref" ]] && continue
        hubref="$ref"
        [[ -n "${REGISTRY_URL:-}" && "$hubref" == "$REGISTRY_URL/"* ]] && hubref="${hubref#"$REGISTRY_URL"/}"
        case "$seen" in *",$hubref,"*) continue;; esac
        seen="${seen}${hubref},"
        refs+=("$hubref")
    done < <(get_services)

    local src=""
    if [[ ${#refs[@]} -gt 0 ]]; then
        echo "Images referenced by this compose (pick one to mirror from Hub):"
        local i=1 r; for r in "${refs[@]}"; do echo "  $i. $r"; i=$((i + 1)); done
        echo "  c. type a custom image"
        local sel; read -rp "Select [number / c]: " sel
        if [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#refs[@]} )); then
            src="${refs[$((sel - 1))]}"
        elif [[ "$sel" =~ ^[Cc]$ ]]; then
            read -rp "Image to mirror from Hub (e.g. postgres:15.8-alpine): " src
        else
            error "Invalid selection."; return 1
        fi
    else
        read -rp "Image to mirror from Hub (e.g. postgres:15.8-alpine): " src
    fi
    src=$(echo "$src" | xargs)
    [[ -z "$src" ]] && { error "No image given."; return 1; }

    # Confirm/adjust the exact Hub ref before pulling — lets you fix the owner
    # (e.g. 'minio' -> 'minio/minio') or tag when the compose ref was prefixed.
    read -rp "Confirm Hub image to pull [$src]: " edit; src=$(echo "${edit:-$src}" | xargs)
    [[ -z "$src" ]] && { error "No image given."; return 1; }

    registry_login hub      || warn "Hub login failed — continuing (public images may still pull anonymously)."
    registry_login internal || { error "Internal registry login failed — cannot push."; return 1; }

    info "Pulling $src from Hub..."
    docker pull "$src" || { error "Pull failed for $src."; return 1; }
    local dest="${target}/${src##*/}"
    docker tag "$src" "$dest"
    info "Pushing $dest ..."
    docker push "$dest" && { success "Mirrored $src -> $dest"; audit "MIRROR" "src=$src dest=$dest"; } \
        || { error "Push failed."; return 1; }
}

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

test_registry_connectivity() {
    local target="${REGISTRY_URL:-}"
    [[ -z "$target" ]] && read -rp "Internal registry URL to test: " target
    [[ -z "$target" ]] && { error "Registry URL required."; return 1; }

    info "Checking $target/v2/_catalog ..."
    local auth_args=()
    [[ -n "${REGISTRY_USERNAME:-}" ]] && auth_args=(-u "${REGISTRY_USERNAME}:${REGISTRY_PASSWORD:-}")
    local response
    response=$(curl -sk --max-time 5 -w "\n%{http_code}" "${auth_args[@]}" "http://${target}/v2/_catalog" 2>/dev/null)
    local code="${response##*$'\n'}"
    local body="${response%$'\n'*}"

    case "$code" in
        200) success "Reachable and authenticated. Repositories:"; echo "$body" ;;
        401) warn "Reachable, but authentication failed — check Registry username/password." ;;
        000) error "Could not reach $target at all — check network path / firewall (see Setup > Connectivity Check)." ;;
        *)   warn "Unexpected response (HTTP $code): $body" ;;
    esac
}

# GET a registry API path with auth; prints body on 200, else errors. Read-only.
registry_get() {
    [[ -z "${REGISTRY_URL:-}" ]] && { error "REGISTRY_URL not set — Setup > Configure Registry Credentials." >&2; return 1; }
    local auth=(); [[ -n "${REGISTRY_USERNAME:-}" ]] && auth=(-u "${REGISTRY_USERNAME}:${REGISTRY_PASSWORD:-}")
    local resp code body
    resp=$(curl -sk --max-time 8 -w "\n%{http_code}" "${auth[@]}" "http://${REGISTRY_URL}$1" 2>/dev/null)
    code="${resp##*$'\n'}"; body="${resp%$'\n'*}"
    case "$code" in
        200) printf '%s' "$body" ;;
        401) error "Auth failed (401) — check Registry username/password." >&2; return 1 ;;
        000) error "Cannot reach $REGISTRY_URL — check network/firewall." >&2; return 1 ;;
        404) error "Not found (404): $1" >&2; return 1 ;;
        *)   error "HTTP $code for $1" >&2; return 1 ;;
    esac
}

# Extract a JSON string-array field ($1) from stdin. jq if present, else sed.
_json_array() {
    if command -v jq >/dev/null 2>&1; then
        jq -r ".$1[]?" 2>/dev/null
    else
        grep -oE "\"$1\":\[[^]]*\]" | sed -E "s/^\"$1\":\[//; s/\]$//" \
            | tr ',' '\n' | sed -E 's/^[[:space:]]*"//; s/"[[:space:]]*$//' | grep -v '^$'
    fi
}

registry_list_repos() {
    local body; body=$(registry_get "/v2/_catalog") || return 1
    echo "REPOSITORIES in $REGISTRY_URL:"
    echo "--------------------------------------------------------"
    local repos; repos=$(echo "$body" | _json_array repositories)
    [[ -z "$repos" ]] && { info "(registry is empty)"; return; }
    echo "$repos" | sed 's/^/  /'
    info "$(echo "$repos" | grep -c .) repository(ies)."
}

registry_list_tags() {
    local body; body=$(registry_get "/v2/_catalog") || return 1
    local list=() r
    while IFS= read -r r; do [[ -n "$r" ]] && list+=("$r"); done < <(echo "$body" | _json_array repositories)
    [[ ${#list[@]} -eq 0 ]] && { warn "No repositories in $REGISTRY_URL."; return; }
    echo "Select a repository:"; local i=1
    for r in "${list[@]}"; do echo "  $i. $r"; i=$((i + 1)); done
    local n; read -rp "Enter number: " n
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#list[@]} )) || { error "Invalid selection."; return 1; }
    local repo="${list[$((n - 1))]}"
    local tbody; tbody=$(registry_get "/v2/$repo/tags/list") || return 1
    echo "TAGS for $repo:"
    local tags; tags=$(echo "$tbody" | _json_array tags)
    [[ -z "$tags" ]] && { info "  (no tags)"; return; }
    echo "$tags" | sed 's/^/  /'
}

# Per-service: does the tag this compose expects actually exist in the registry?
registry_coverage() {
    require_project
    [[ -z "${REGISTRY_URL:-}" ]] && { error "REGISTRY_URL not set — Setup > Configure Registry Credentials."; return 1; }
    echo "REGISTRY COVERAGE vs $COMPOSE_FILE   (registry: $REGISTRY_URL)"
    echo "--------------------------------------------------------"
    printf "%-16s %-32s %-8s\n" "SERVICE" "repo:tag" "IN REG"
    echo "--------------------------------------------------------"
    local svc
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        local ref short repo tag tbody present
        ref=$(get_service_image "$svc"); [[ -z "$ref" ]] && continue
        short="${ref##*/}"; repo="${short%%:*}"; tag="${short##*:}"
        [[ "$tag" == "$repo" ]] && tag="latest"
        tbody=$(registry_get "/v2/$repo/tags/list" 2>/dev/null)
        if echo "$tbody" | _json_array tags | grep -qx "$tag"; then present="${C_GREEN}YES${C_RESET}"; else present="${C_RED}NO${C_RESET}"; fi
        printf "%-16s %-32s %b\n" "$svc" "$repo:$tag" "$present"
    done < <(get_services)
    info "NO = not yet pushed/synced to this registry (Registry > Sync or Push)."
}

# Read-only "which image transfer do I use?" guide — the image-movement area has
# many overlapping doors (Push/Pull/Sync/Mirror/Import/Save-Load/SFTP); this maps
# each to a situation so you don't have to guess.
transfer_guide() {
    echo "WHICH IMAGE TRANSFER DO I USE?"
    echo "--------------------------------------------------------"
    echo "Answer where you are, then use the arrow:"
    echo ""
    echo "  On the OPEN build box, just built images"
    echo "     -> Build & Push  (or Registry > Push Images) : publish to Hub/registry"
    echo ""
    echo "  On a PRIVATE host, want to run the current images"
    echo "     -> Service Lifecycle > Update  (pulls for you)"
    echo "        or Registry > Pull Images    : registry -> this host"
    echo ""
    echo "  A box that reaches BOTH Hub AND the internal registry"
    echo "     -> Registry > Sync Hub -> Registry : copy the APP images Hub -> internal"
    echo "     -> Registry > Mirror an Image      : add ONE base image (postgres/minio/nginx)"
    echo ""
    echo "  AIR-GAPPED (build box can't reach the registry at all)"
    echo "     1. Images & Bundles > Save Image(s) -> Bundle   (make a .tar)"
    echo "     2. Remote Transfer (SFTP) > Send a Bundle        (carry it across)"
    echo "     3. Registry > Import Bundle -> Registry          (load + push on far side)"
    echo "--------------------------------------------------------"
    echo "One-liners:"
    echo "  Push    local built images  -> target (Hub/registry)"
    echo "  Pull    target              -> this host"
    echo "  Sync    Hub app images      -> internal registry (needs both reachable)"
    echo "  Mirror  one Hub base image  -> internal registry"
    echo "  Import  a transferred bundle-> internal registry (air-gap far side)"
    echo "  Save/Load  images <-> .tar bundle (offline, no network path)"
    echo "  SFTP    the transport that carries a bundle/backup host -> host"
    echo "--------------------------------------------------------"
    echo "Tip: Registry > Show Pull Sources shows where each service resolves FROM."
}

menu_registry() {
    while true; do
        banner
        echo "REGISTRY ($ENVIRONMENT) — push target: ${PUSH_TARGET:-mode default}"
        echo "--------------------------------------------------------"
        echo "Push/Pull follow your network mode: open -> Docker Hub,"
        echo "private -> internal registry. Air-gapped: Save bundle (Image Mgmt)"
        echo "-> SFTP -> Import (7). Browse (1-3) reads the internal registry."
        echo "--------------------------------------------------------"
        echo " BROWSE  (read-only, internal registry)"
        echo "1. List Repositories              what's stored in the registry"
        echo "2. List Tags                      pick a repo, see its versions"
        echo "3. Coverage vs Compose            are this tier's images present?"
        echo "4. Show Pull Sources              per-service: Registry vs Hub"
        echo " TRANSFER"
        echo "5. Push Images                    built/local images -> target"
        echo "6. Pull Images                    target -> this host"
        echo "7. Sync Hub -> Registry           needs both reachable"
        echo "8. Import Bundle -> Registry      after SFTP transfer"
        echo "9. Mirror an Image (Hub -> reg)   e.g. a new base image"
        echo " CONFIG"
        echo "10. Registry Status               show current config"
        echo "11. Test Registry Connectivity"
        echo "12. Which transfer do I use?      guide — push/pull/sync/mirror/bundle"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) registry_list_repos ;;
            2) registry_list_tags ;;
            3) registry_coverage ;;
            4) show_pull_sources ;;
            5) push_images ;;
            6) pull_images ;;
            7) sync_hub_to_registry ;;
            8) bundle_to_registry ;;
            9) mirror_image ;;
            10) registry_status ;;
            11) test_registry_connectivity ;;
            12) transfer_guide ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}


# --- Environment ---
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

env_sync_check() {
    need_project_env || return 1
    info "Comparing $ENV_FILE against values live in running containers:"; echo ""
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        local name; name=$(get_container_name "$svc")
        { [[ -z "$name" ]] || ! docker ps --format '{{.Names}}' | grep -qx "$name"; } && continue
        while IFS='=' read -r key want; do
            [[ -z "$key" || "$key" == \#* ]] && continue
            local live; live=$(docker exec "$name" printenv "$key" 2>/dev/null) || continue
            [[ "$live" == "$want" ]] \
                && echo -e "  ${C_GREEN}SYNC${C_RESET}  $svc  $key" \
                || echo -e "  ${C_RED}DRIFT${C_RESET} $svc  $key"
        done < "$ENV_FILE"
    done < <(get_services)
    echo ""
    info "DRIFT = .env differs from the running container — Service Lifecycle > Update to apply."
}

env_audit() {
    require_project
    [[ -f "$COMPOSE_FILE" ]] || { error "No compose file selected."; return 1; }
    [[ -f "$ENV_FILE" ]] || { error "$ENV_FILE missing."; return 1; }
    local refs have
    refs=$(grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*' "$COMPOSE_FILE" | sed 's/^\${//' | sort -u)
    have=$(grep -Ev '^\s*(#|$)' "$ENV_FILE" | cut -d= -f1 | sed 's/[[:space:]]*$//' | sort -u)

    echo "ENV AUDIT — $COMPOSE_FILE vs $ENV_FILE"
    echo "--------------------------------------------------------"
    local missing extra
    missing=$(comm -23 <(echo "$refs") <(echo "$have"))
    extra=$(comm -13 <(echo "$refs") <(echo "$have"))

    if [[ -n "$missing" ]]; then
        echo "$missing" | while read -r k; do [[ -n "$k" ]] && echo -e "  ${C_RED}MISSING${C_RESET} $k (referenced in compose, not in .env)"; done
    else
        success "No compose-referenced vars are missing from .env."
    fi
    echo ""
    if [[ -n "$extra" ]]; then
        echo "$extra" | while read -r k; do [[ -n "$k" ]] && echo -e "  ${C_YELLOW}EXTRA${C_RESET}   $k (in .env, not used by any service in this compose — prune-able on this tier)"; done
    else
        info "No extra keys in .env."
    fi
    echo ""
    info "MISSING with an inline \${VAR:-default} in compose is OK; the rest resolve empty at deploy."
}

# Fail-early gate run before every deploy. Blocks on:
#  (a) malformed .env lines (not blank / # / KEY=value) — docker rejects these;
#  (b) compose vars referenced WITHOUT a default ( ${VAR}, not ${VAR:-x} ) that
#      are absent from .env — the classic "in compose but forgot in .env".
# Returns non-zero (deploy aborts) if either is found. Quiet on success.
env_preflight() {
    [[ -f "$ENV_FILE" ]] || { error "$ENV_FILE missing — cannot deploy."; return 1; }
    local ok=0

    local bad; bad=$(grep -nvE '^[[:space:]]*($|#|[A-Za-z_][A-Za-z0-9_]*=)' "$ENV_FILE")
    if [[ -n "$bad" ]]; then
        error "Malformed line(s) in $ENV_FILE (must be KEY=value):"
        echo "$bad" | sed 's/^/    /'
        ok=1
    fi

    # required = ${VAR} with no default/modifier (closing brace right after name).
    # A var counts as satisfied if it's in .env OR already exported in this
    # process's environment — deploy.sh exports REGISTRY_URL/DOCKER_USERNAME (and
    # passes TAG inline), and docker compose interpolates from the environment
    # too, so those must NOT be reported as missing just because they're not in .env.
    local required; required=$(grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*\}' "$COMPOSE_FILE" 2>/dev/null | sed -E 's/^\$\{|\}$//g' | sort -u)
    local missing=() n
    while IFS= read -r n; do
        [[ -z "$n" ]] && continue
        [[ -n "${!n:-}" ]] && continue                       # provided via environment/export
        grep -qE "^[[:space:]]*$n=" "$ENV_FILE" || missing+=("$n")
    done <<< "$required"
    if [[ ${#missing[@]} -gt 0 ]]; then
        error "Required env referenced in compose (no default) but absent from $ENV_FILE:"
        printf '    %s\n' "${missing[@]}"
        warn "Add them to $ENV_FILE (or give the compose ref a default) before deploying."
        ok=1
    fi
    return $ok
}

# Check the .env against BOTH compose files (dev + prod) at once — lists any
# required var (referenced without a default) each file needs but .env lacks.
# Run on the box holding the master .env to confirm it covers every tier.
env_check_all_compose() {
    require_project
    [[ -f "$ENV_FILE" ]] || { error "$ENV_FILE missing."; return 1; }
    local files=() f
    for f in "$PROJECT_DIR/docker-compose.dev.yml" "$PROJECT_DIR/docker-compose.yml"; do
        [[ -f "$f" ]] && files+=("$f")
    done
    [[ ${#files[@]} -eq 0 ]] && { warn "No compose files found in $PROJECT_DIR."; return; }
    echo "ENV COVERAGE — $ENV_FILE vs compose files"
    echo "--------------------------------------------------------"
    local any=0
    for f in "${files[@]}"; do
        echo "== $(basename "$f") =="
        local required n missing=()
        required=$(grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*\}' "$f" 2>/dev/null | sed -E 's/^\$\{|\}$//g' | sort -u)
        while IFS= read -r n; do
            [[ -z "$n" ]] && continue
            grep -qE "^[[:space:]]*$n=" "$ENV_FILE" || missing+=("$n")
        done <<< "$required"
        if [[ ${#missing[@]} -eq 0 ]]; then
            success "  all required (no-default) vars present"
        else
            any=1; printf "  ${C_RED}MISSING${C_RESET} %s\n" "${missing[@]}"
        fi
    done
    echo ""
    [[ $any -eq 0 ]] && success "Master .env covers every tier's required vars." \
                     || warn "Add the MISSING vars above so both dev and prod deploy cleanly."
}

# Timestamped backup of the env file before any destructive edit.
env_backup_file() {
    local b="$ENV_FILE.bak.$(date +%Y%m%d_%H%M%S)"
    cp "$ENV_FILE" "$b" 2>/dev/null && info "Backup: $b"
}

# Remove one key from .env (chosen from a list, no manual typing).
env_remove_key() {
    require_project
    [[ -f "$ENV_FILE" ]] || { error "$ENV_FILE missing."; return 1; }
    local keys=() k
    while IFS= read -r k; do [[ -n "$k" ]] && keys+=("$k"); done \
        < <(grep -Ev '^\s*(#|$)' "$ENV_FILE" | cut -d= -f1 | sed 's/[[:space:]]*$//')
    [[ ${#keys[@]} -eq 0 ]] && { warn "No keys in $ENV_FILE."; return; }
    echo "Select a key to remove:"; local i=1
    for k in "${keys[@]}"; do echo "  $i. $k"; i=$((i + 1)); done
    local n; read -rp "Enter number: " n
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#keys[@]} )) || { error "Invalid selection."; return 1; }
    local key="${keys[$((n - 1))]}"
    confirm "Delete '$key' from $ENV_FILE?" || { info "Aborted."; return; }
    env_backup_file
    grep -vE "^[[:space:]]*$key=" "$ENV_FILE" > "$ENV_FILE.tmp" && mv "$ENV_FILE.tmp" "$ENV_FILE"
    success "Removed $key."; audit "ENV-REMOVE-KEY" "key=$key file=$ENV_FILE"
}

# Clear ALL keys from .env (keeps a timestamped backup). For trimming a copied
# .env down on a server that doesn't need most of it.
env_clear_all() {
    require_project
    [[ -f "$ENV_FILE" ]] || { error "$ENV_FILE missing."; return 1; }
    local count; count=$(grep -cE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=' "$ENV_FILE")
    warn "This deletes ALL $count key(s) from $ENV_FILE (a backup is kept)."
    confirm "Clear the entire $ENV_FILE?" || { info "Aborted."; return; }
    confirm "Really wipe it? The app will have no env until you re-add keys." || { info "Aborted."; return; }
    env_backup_file
    : > "$ENV_FILE"
    success "Cleared $ENV_FILE ($count key(s) removed)."; audit "ENV-CLEAR-ALL" "removed=$count file=$ENV_FILE"
}

# Remove keys that are in .env but NOT referenced anywhere in this compose —
# i.e. not mapped to any service, so this tier's containers never use them.
# Ideal for the "copy the full .env to every server, then trim per tier"
# workflow (e.g. admin-only vars on the client tier). Lists them; backup kept.
env_prune_extras() {
    require_project
    [[ -f "$COMPOSE_FILE" ]] || { error "No compose file selected."; return 1; }
    [[ -f "$ENV_FILE" ]] || { error "$ENV_FILE missing."; return 1; }
    local refs have extra
    refs=$(grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*' "$COMPOSE_FILE" | sed 's/^\${//' | sort -u)
    have=$(grep -Ev '^\s*(#|$)' "$ENV_FILE" | cut -d= -f1 | sed 's/[[:space:]]*$//' | sort -u)
    extra=$(comm -13 <(echo "$refs") <(echo "$have"))
    [[ -z "$extra" ]] && { success "No extra keys — every .env key is used by this compose."; return; }
    local cnt; cnt=$(echo "$extra" | grep -c .)
    echo "Extra keys (in $ENV_FILE, not used by any service in this compose):"
    echo "$extra" | sed 's/^/  /'
    info "Safe to drop on THIS tier — other tiers may still need them, so keep"
    info "your master .env elsewhere. A timestamped backup is kept regardless."
    confirm "Remove these $cnt key(s)?" || { info "Aborted."; return; }
    env_backup_file
    local k
    while IFS= read -r k; do
        [[ -z "$k" ]] && continue
        grep -vE "^[[:space:]]*$k=" "$ENV_FILE" > "$ENV_FILE.tmp" && mv "$ENV_FILE.tmp" "$ENV_FILE"
    done <<< "$extra"
    success "Removed $cnt extra key(s)."; audit "ENV-PRUNE-EXTRAS" "removed=$cnt file=$ENV_FILE"
}

menu_env() {
    while true; do
        banner
        echo "ENVIRONMENT"
        echo "--------------------------------------------------------"
        echo "Acts on the active env file: $ENV_FILE"
        echo "(switch env/network in Setup > Switch Network Mode)."
        echo "--------------------------------------------------------"
        echo " VIEW"
        echo "1. Env Status         list which keys are set / empty"
        echo "2. Env Show All       values, secrets masked"
        echo " CHECK"
        echo "3. Env Audit          this compose vs .env — missing/extra"
        echo "4. Check All Compose  dev + prod vs .env — required coverage"
        echo "5. Env Sync Check     running containers vs .env — find drift"
        echo "6. Deploy Preflight   fail-early check (malformed / missing required)"
        echo " EDIT / CLEAN"
        echo "7. Env Edit           open in an editor"
        echo "8. Remove a Key       pick from list (backup kept)"
        echo "9. Prune Extra Keys   drop keys not used by this compose (backup kept)"
        echo "10. Clear ALL Keys    wipe the file — irreversible (backup kept)"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) env_status ;;
            2) env_show_all ;;
            3) env_audit ;;
            4) env_check_all_compose ;;
            5) env_sync_check ;;
            6) env_preflight && success "Preflight OK — no malformed lines or missing required vars." ;;
            7) env_edit ;;
            8) env_remove_key ;;
            9) env_prune_extras ;;
            10) env_clear_all ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}


# --- Deployment ---
# Four list-based verbs. Every one prompts for services (Enter = ALL) via
# pick_services. Semantics:
#   Deploy  = start/create from the LOCAL image (no pull) — minimal disruption.
#   Update  = pull latest + migrate + force-recreate — the everyday "apply my
#             changes / new version": applies BOTH new images AND new .env/
#             compose values (absorbs the old Redeploy + Apply-Config actions).
#   Restart = process only — does NOT apply .env/compose changes.
#   Stop    = stop selected containers (kept). Full teardown (down/-v) -> Volumes.

deploy() {
    need_project_env || return 1
    env_preflight || return 1
    local svcs=(); mapfile -t svcs < <(pick_services) || return 1
    [[ ${#svcs[@]} -eq 0 ]] && { error "Nothing selected."; return 1; }
    get_version_for_deploy || return 1
    info "Deploying $ENVIRONMENT (tag: $VERSION) from local image: ${svcs[*]}"
    if TAG="$VERSION" dc --env-file "$ENV_FILE" up -d "${svcs[@]}"; then
        record_deployed_version "$VERSION" "deploy(${svcs[*]})"
        success "Deployed: ${svcs[*]}"
    else
        error "Deploy failed."
    fi
}

# The one "make it current" action: pull -> migrate -> force-recreate. Covers
# the priority workflow (add ${NEW_VAR} to a service's compose environment: +
# NEW_VAR=... to .env -> have it land in the running container). The
# --env-file + --force-recreate on step 3 GUARANTEE the new env/compose mapping
# is written into the recreated container (plain up -d / restart may miss it).
update_stack() {
    need_project_env || return 1
    env_preflight || return 1
    local svcs=(); mapfile -t svcs < <(pick_services) || return 1
    [[ ${#svcs[@]} -eq 0 ]] && { error "Nothing selected."; return 1; }
    get_version_for_deploy || return 1
    pull_source_check
    docker_login_check
    info "Update ($ENVIRONMENT, tag: $VERSION): pull -> migrate -> recreate  [${svcs[*]}]"

    # 1) Pull — NON-FATAL. An env-only change must still apply when the registry
    #    is unreachable (cross-subnet / offline): warn and continue on failure.
    if ! TAG="$VERSION" dc --env-file "$ENV_FILE" pull "${svcs[@]}"; then
        warn "Pull failed / registry unreachable — continuing with the local images."
    fi
    # 2) Flyway migrate (fail-fast) — a bad migration must not leave half-updated
    #    app containers running.
    if get_services | grep -qx flyway; then
        info "Running Flyway migrations before recreate..."
        run_flyway migrate || { error "Migration failed — aborting update (containers not recreated)."; return 1; }
    fi
    # 3) Recreate so new image + new env/compose values land in the containers.
    if TAG="$VERSION" dc --env-file "$ENV_FILE" up -d --force-recreate "${svcs[@]}"; then
        record_deployed_version "$VERSION" "update(${svcs[*]})"
        success "Update complete (tag: $VERSION). Verify with Environment > Env Sync Check."
    else
        error "Recreate failed."
    fi
}

restart() {
    require_project
    local svcs=(); mapfile -t svcs < <(pick_services) || return 1
    [[ ${#svcs[@]} -eq 0 ]] && { error "Nothing selected."; return 1; }
    warn "Restart is process-only — it does NOT apply .env/compose changes (use Update for that)."
    dc restart "${svcs[@]}" && success "Restarted: ${svcs[*]}" || error "Restart failed."
}

stop() {
    require_project
    local svcs=(); mapfile -t svcs < <(pick_services) || return 1
    [[ ${#svcs[@]} -eq 0 ]] && { error "Nothing selected."; return 1; }
    confirm "Stop: ${svcs[*]}? (containers kept, not removed)" || return
    dc stop "${svcs[@]}" && success "Stopped: ${svcs[*]}" || error "Stop failed."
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
    local svc; svc=$(pick_service) || return 1
    local name; name=$(require_running "$svc") || return 1
    info "Opening shell in $name (type 'exit' to leave)..."
    docker exec -it "$name" sh -c "command -v bash >/dev/null 2>&1 && exec bash || exec sh"
}

container_inspect() {
    require_project
    local svc; svc=$(pick_service) || return 1
    local name; name=$(container_of "$svc") || return 1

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

# One-glance table of every service: image, published ports, status, health.
services_overview() {
    require_project
    echo "SERVICES OVERVIEW ($ENVIRONMENT)"
    echo "--------------------------------------------------------"
    printf "%-16s %-30s %-22s %-9s %-8s\n" "SERVICE" "IMAGE" "PUBLISHED PORTS" "STATUS" "HEALTH"
    echo "--------------------------------------------------------"
    local svc
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        local ref name img status health ports
        ref=$(get_service_image "$svc"); img="${ref##*/}"
        name=$(get_container_name "$svc")
        if [[ -n "$name" ]] && docker ps --format '{{.Names}}' | grep -qx "$name"; then
            status=$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null)
            health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}' "$name" 2>/dev/null)
            ports=$(docker inspect -f '{{range $p,$c := .NetworkSettings.Ports}}{{if $c}}{{(index $c 0).HostPort}}->{{$p}} {{end}}{{end}}' "$name" 2>/dev/null)
        else
            status="stopped"; health="-"; ports="-"
        fi
        printf "%-16s %-30s %-22s %-9s %-8s\n" "$svc" "${img:--}" "${ports:--}" "$status" "$health"
    done < <(get_services)
}

# Per-service view of what the service NEEDS (from compose): ports, expose,
# volumes, env (secret values masked), resource limits — plus live CPU/MEM if
# running. Config view needs jq; falls back to runtime inspect without it.
service_details() {
    require_project
    local svc; svc=$(pick_service) || return 1

    if ! command -v jq >/dev/null 2>&1; then
        warn "jq not installed — showing runtime inspect instead (install jq for the compose config view)."
        container_inspect_prepicked "$svc"
        return
    fi
    local json; json=$(dc config --format json 2>/dev/null)
    [[ -z "$json" ]] && { error "Compose did not resolve — cannot read service config."; return 1; }

    echo "SERVICE DETAILS — $svc ($ENVIRONMENT)"
    echo "--------------------------------------------------------"
    printf "Image     : %s\n" "$(echo "$json" | jq -r --arg s "$svc" '.services[$s].image // "-"')"
    printf "Resources : %s\n" "$(echo "$json" | jq -r --arg s "$svc" '.services[$s].deploy.resources.limits // {} | "cpus=\(.cpus // "-") memory=\(.memory // "-")"')"

    echo "Ports (host -> container):"
    echo "$json" | jq -r --arg s "$svc" '.services[$s].ports // [] | .[] | "  \(.published // "?") -> \(.target)/\(.protocol // "tcp")"' | _or_none
    echo "Exposed (internal only):"
    echo "$json" | jq -r --arg s "$svc" '.services[$s].expose // [] | .[] | "  \(.)"' | _or_none
    echo "Volumes:"
    echo "$json" | jq -r --arg s "$svc" '.services[$s].volumes // [] | .[] | if type=="object" then "  \(.source // "?") -> \(.target)" + (if .read_only then " (ro)" else "" end) else "  \(.)" end' | _or_none
    echo "Environment (keys; secrets masked):"
    echo "$json" | jq -r --arg s "$svc" '.services[$s].environment // {} | to_entries[] | "\(.key)=\(.value|tostring)"' \
        | while IFS='=' read -r k v; do
              if [[ "$k" =~ (PASSWORD|SECRET|KEY|TOKEN|PASS)$ ]]; then printf "  %-32s %s\n" "$k" "****"; else printf "  %-32s %s\n" "$k" "$v"; fi
          done | _or_none

    local name; name=$(get_container_name "$svc")
    if [[ -n "$name" ]] && docker ps --format '{{.Names}}' | grep -qx "$name"; then
        echo "Live usage:"
        docker stats --no-stream --format "  CPU {{.CPUPerc}}   MEM {{.MemUsage}} ({{.MemPerc}})" "$name" 2>/dev/null
    else
        echo "Live usage: (not running)"
    fi
}

# Prints "  (none)" when its stdin is empty; otherwise passes it through.
_or_none() { local out; out=$(cat); [[ -n "$out" ]] && echo "$out" || echo "  (none)"; }

# container_inspect variant that takes an already-picked service (no prompt).
container_inspect_prepicked() {
    local svc="$1"; local name; name=$(container_of "$svc") || return 1
    echo "RUNTIME INSPECT — $svc ($name)"; echo "----"
    docker inspect -f 'Image   : {{.Config.Image}}
Status  : {{.State.Status}}
Ports   : {{range $p,$c := .NetworkSettings.Ports}}{{if $c}}{{(index $c 0).HostPort}}->{{$p}} {{end}}{{end}}
Expose  : {{range $p,$v := .Config.ExposedPorts}}{{$p}} {{end}}' "$name" 2>/dev/null
    echo "Volumes :"; docker inspect -f '{{range .Mounts}}  {{.Source}} -> {{.Destination}}{{println}}{{end}}' "$name" 2>/dev/null
    echo "Env (keys; secrets masked):"
    docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$name" 2>/dev/null \
        | while IFS='=' read -r k v; do [[ -z "$k" ]] && continue
              if [[ "$k" =~ (PASSWORD|SECRET|KEY|TOKEN|PASS)$ ]]; then printf "  %-32s %s\n" "$k" "****"; else printf "  %-32s %s\n" "$k" "$v"; fi; done
}

# --- Service Toolbox (exec + service-specific admin, guarded by detection) ---

# Run an interactive shell or a one-off command inside a chosen service.
exec_in_service() {
    require_project
    local svc; svc=$(pick_service) || return 1
    local name; name=$(require_running "$svc") || return 1
    read -rp "Command to run in $svc (blank = cancel): " cmd
    [[ -z "$cmd" ]] && { info "Nothing to run."; return; }
    docker exec -it "$name" sh -lc "$cmd"
}

# Print a running container's ACTUAL runtime environment as a sorted KEY | VALUE
# table (secrets masked). This is the live truth inside the container (image
# defaults + compose + env_file) — replaces running `docker exec -it <id> env`
# by hand. Distinct from Service Details, which shows compose-DECLARED env.
container_env() {
    require_project
    local svc; svc=$(pick_service) || return 1
    local name; name=$(require_running "$svc") || return 1
    echo "CONTAINER ENV — $svc ($name)   [live runtime, secrets masked]"
    echo "--------------------------------------------------------"
    printf "%-34s | %s\n" "KEY" "VALUE"
    echo "--------------------------------------------------------"
    docker exec "$name" env 2>/dev/null | sort | while IFS='=' read -r k v; do
        [[ -z "$k" ]] && continue
        [[ "$k" =~ (PASSWORD|SECRET|KEY|TOKEN|PASS)$ ]] && v="****(masked)"
        printf "%-34s | %s\n" "$k" "$v"
    done
}

# --- Postgres helpers (auto-detected; error if this compose has no Postgres) ---
_pg_name() {
    require_project
    local svc; svc=$(find_postgres_service)
    [[ -z "$svc" ]] && { error "No Postgres service in this compose ($ENVIRONMENT)."; return 1; }
    get_container_name "$svc"
}
pg_sql() {   # feed SQL/meta-commands via stdin (uses container's own creds)
    local name; name=$(_pg_name) || return 1
    docker exec -i "$name" sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1' <<SQL
$1
SQL
}
pg_reload()  { pg_sql "SELECT pg_reload_conf();" && { success "Reloaded postgresql.conf + pg_hba.conf."; audit "PG-RELOAD" "pg_reload_conf"; }; }
pg_shell()   { local n; n=$(_pg_name) || return 1; info "psql shell (\\q to quit)"; docker exec -it "$n" sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"'; }
pg_list_dbs(){ pg_sql "SELECT datname FROM pg_database WHERE datistemplate=false ORDER BY 1;"; }
pg_conns()   { pg_sql "SELECT pid, usename, application_name, client_addr, state FROM pg_stat_activity ORDER BY state;"; }
pg_sizes()   { pg_sql "SELECT datname, pg_size_pretty(pg_database_size(datname)) AS size FROM pg_database WHERE datistemplate=false ORDER BY 2 DESC;"; }

# Top tables by total on-disk size (table + its indexes + toast), current DB.
pg_table_sizes() {
    pg_sql "SELECT n.nspname AS schema, c.relname AS table,
                   pg_size_pretty(pg_total_relation_size(c.oid))                              AS total,
                   pg_size_pretty(pg_relation_size(c.oid))                                    AS table_only,
                   pg_size_pretty(pg_total_relation_size(c.oid) - pg_relation_size(c.oid))    AS indexes_toast
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind = 'r' AND n.nspname NOT IN ('pg_catalog','information_schema')
            ORDER BY pg_total_relation_size(c.oid) DESC
            LIMIT 25;"
}

# Active (non-idle) queries, longest first — the "what's hammering the DB" view.
pg_long_queries() {
    pg_sql "SELECT pid, usename AS user, state,
                   round(EXTRACT(EPOCH FROM (now() - query_start)))::int AS secs,
                   left(regexp_replace(query, '\s+', ' ', 'g'), 80)       AS query
            FROM pg_stat_activity
            WHERE state <> 'idle' AND query_start IS NOT NULL
              AND pid <> pg_backend_pid()
            ORDER BY secs DESC NULLS LAST;"
}

# Terminate a chosen backend (rolls back its transaction). Lists first, then asks.
pg_kill_query() {
    pg_long_queries
    local pid; read -rp "PID to terminate (blank = cancel): " pid
    [[ -z "$pid" ]] && { info "Cancelled."; return; }
    [[ "$pid" =~ ^[0-9]+$ ]] || { error "PID must be a number."; return 1; }
    confirm "Terminate backend pid $pid? Its current transaction is rolled back." || { info "Aborted."; return; }
    pg_sql "SELECT pg_terminate_backend($pid) AS terminated;" \
        && { success "Sent terminate to pid $pid."; audit "PG-KILL" "pid=$pid"; }
}

# Who is blocking whom — sessions waiting on a lock and the PIDs holding it.
pg_locks() {
    pg_sql "SELECT a.pid           AS blocked_pid,
                   a.usename       AS blocked_user,
                   pg_blocking_pids(a.pid) AS blocking_pids,
                   left(regexp_replace(a.query, '\s+', ' ', 'g'), 70) AS blocked_query
            FROM pg_stat_activity a
            WHERE cardinality(pg_blocking_pids(a.pid)) > 0
            ORDER BY a.pid;"
}

# --- MinIO helpers (via a throwaway minio/mc container on the same network) ---
minio_mc() {   # run: minio_mc <mc-subcommand...>
    require_project
    local svc; svc=$(find_minio_service)
    [[ -z "$svc" ]] && { error "No MinIO service in this compose ($ENVIRONMENT)."; return 1; }
    local name; name=$(get_container_name "$svc") || return 1
    local user pass net
    user=$(docker exec "$name" printenv MINIO_ROOT_USER 2>/dev/null)
    pass=$(docker exec "$name" printenv MINIO_ROOT_PASSWORD 2>/dev/null)
    net=$(docker inspect "$name" -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}' 2>/dev/null | head -n1)
    docker run --rm --network "$net" -e MC_HOST_m="http://${user}:${pass}@${svc}:9000" minio/mc "$@"
}
minio_buckets()  { minio_mc ls m; }
minio_du()       { minio_mc du m; }
minio_admin()    { minio_mc admin info m; }
minio_mkbucket() { local b; read -rp "New bucket name: " b; [[ -z "$b" ]] && { info "Cancelled."; return; }; minio_mc mb "m/$b" && audit "MINIO-MKBUCKET" "bucket=$b"; }

# List buckets and let the user pick one; prints the bucket name (menu -> stderr).
_minio_pick_bucket() {
    local buckets=() b
    while IFS= read -r b; do [[ -n "$b" ]] && buckets+=("$b"); done \
        < <(minio_mc ls m 2>/dev/null | awk '{print $NF}' | sed 's#/*$##' | grep -v '^$')
    [[ ${#buckets[@]} -eq 0 ]] && { error "No buckets found (or MinIO unreachable)." >&2; return 1; }
    echo "Select a bucket:" >&2
    local i=1; for b in "${buckets[@]}"; do echo "  $i. $b" >&2; i=$((i + 1)); done
    local n; read -rp "Enter number: " n >&2
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#buckets[@]} )) || { error "Invalid selection." >&2; return 1; }
    echo "${buckets[$((n - 1))]}"
}

# Browse: list every object in a chosen bucket (recursive).
minio_ls() {
    local b; b=$(_minio_pick_bucket) || return 1
    info "Objects in '$b' (recursive):"
    minio_mc ls --recursive "m/$b"
}

# Inspect one object: size, last-modified, metadata, encryption.
minio_stat() {
    local b; b=$(_minio_pick_bucket) || return 1
    local key; read -rp "Object key (path within $b): " key; key=$(echo "$key" | xargs)
    [[ -z "$key" ]] && { info "Cancelled."; return; }
    minio_mc stat "m/$b/$key"
}

# Mirror ONE bucket into .deploy-data/backups/ — the per-bucket counterpart to
# the full MinIO backup. Lands where Remote Transfer + restore already look.
# Needs a host volume mount, so it runs its own `docker run` (not minio_mc).
minio_mirror_bucket() {
    require_project
    local svc; svc=$(find_minio_service)
    [[ -z "$svc" ]] && { error "No MinIO service in this compose ($ENVIRONMENT)."; return 1; }
    local b; b=$(_minio_pick_bucket) || return 1
    local name user pass net ts out
    name=$(get_container_name "$svc")
    user=$(docker exec "$name" printenv MINIO_ROOT_USER 2>/dev/null)
    pass=$(docker exec "$name" printenv MINIO_ROOT_PASSWORD 2>/dev/null)
    net=$(docker inspect "$name" -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}' 2>/dev/null | head -n1)
    ts=$(date +%Y%m%d_%H%M%S); out="$BACKUP_DIR/minio_${ENVIRONMENT}_${b}_${ts}"
    mkdir -p "$out"
    info "Mirroring bucket '$b' -> $out"
    if docker run --rm --network "$net" -v "$out:/backup" \
        -e MC_HOST_m="http://${user}:${pass}@${svc}:9000" \
        minio/mc mirror --overwrite "m/$b" /backup; then
        if [[ -n "$(ls -A "$out" 2>/dev/null)" ]]; then
            success "Mirrored: $(basename "$out") ($(du -sh "$out" 2>/dev/null | cut -f1))"
            audit "MINIO-MIRROR" "bucket=$b -> $(basename "$out")"
        else
            warn "Nothing mirrored (empty bucket?) — removing empty folder."; rmdir "$out" 2>/dev/null
        fi
    else
        error "Mirror failed."; rm -rf "$out"
    fi
}

# Danger zone: delete all objects in a bucket (bucket itself kept). Irreversible.
minio_empty_bucket() {
    local b; b=$(_minio_pick_bucket) || return 1
    warn "This DELETES ALL objects in bucket '$b' — irreversible."
    confirm "Empty bucket '$b'?" || { info "Aborted."; return; }
    confirm "Really delete every object in '$b'? This cannot be undone." || { info "Aborted."; return; }
    minio_mc rm --recursive --force "m/$b" \
        && { success "Emptied '$b'."; audit "MINIO-EMPTY" "bucket=$b"; } \
        || error "Failed to empty '$b'."
}

# Danger zone: remove a bucket AND its contents. Irreversible.
minio_remove_bucket() {
    local b; b=$(_minio_pick_bucket) || return 1
    warn "This REMOVES bucket '$b' and ALL its contents — irreversible."
    confirm "Remove bucket '$b'?" || { info "Aborted."; return; }
    confirm "Really remove '$b' entirely? This cannot be undone." || { info "Aborted."; return; }
    minio_mc rb --force "m/$b" \
        && { success "Removed bucket '$b'."; audit "MINIO-RB" "bucket=$b"; } \
        || error "Failed to remove '$b'."
}

# --- nginx helpers (auto-detected by presence of the nginx binary) ---
find_nginx_service() {
    local s n
    while IFS= read -r s; do
        [[ -z "$s" ]] && continue
        n=$(get_container_name "$s"); [[ -z "$n" ]] && continue
        docker exec "$n" sh -c 'command -v nginx' >/dev/null 2>&1 && { echo "$s"; return; }
    done < <(get_services)
    echo ""
}
_nginx_name() {
    require_project
    local svc; svc=$(find_nginx_service)
    [[ -z "$svc" ]] && { error "No running nginx service detected in this compose."; return 1; }
    get_container_name "$svc"
}
nginx_test()   { local n; n=$(_nginx_name) || return 1; docker exec "$n" nginx -t; }
nginx_reload() {
    local n; n=$(_nginx_name) || return 1
    if docker exec "$n" nginx -t; then
        docker exec "$n" nginx -s reload && { success "nginx reloaded."; audit "NGINX-RELOAD" "container=$n"; }
    else
        error "Config test failed — NOT reloading."
    fi
}

# --- HashiCorp Vault helpers (auto-detected via VAULT_ADDR; CLI runs in-container) ---
# The container already has VAULT_ADDR set, so `docker exec … vault …` targets the
# right server. If Vault uses self-signed TLS you may need VAULT_SKIP_VERIFY=1 in
# the container env. Tokens are prompted when not in the container, never stored.
_vault_name() {
    require_project
    local svc; svc=$(find_vault_service)
    [[ -z "$svc" ]] && { error "No Vault service in this compose ($ENVIRONMENT)."; return 1; }
    get_container_name "$svc"
}

# Resolve a usable VAULT_TOKEN: prefer the container's env, else prompt (never
# stored). Prints the token; empty + return 1 if none supplied.
_vault_token() {
    local name="$1" token
    token=$(docker exec "$name" printenv VAULT_TOKEN 2>/dev/null)
    if [[ -z "$token" ]]; then
        read -rsp "Vault token: " token >&2; echo "" >&2
    fi
    [[ -z "$token" ]] && { error "A Vault token is required for this operation." >&2; return 1; }
    printf '%s' "$token"
}

# Status — no token needed. (vault status exits 2 when sealed; that's info, not an error.)
vault_status() {
    local n; n=$(_vault_name) || return 1
    docker exec "$n" vault status || true
}

# Unseal — Vault comes up SEALED after any restart/redeploy. Enter key shares one
# at a time (fed via stdin so keys don't show in the process list) until unsealed.
vault_unseal() {
    local n; n=$(_vault_name) || return 1
    info "Enter unseal key shares one per prompt (blank = stop). Repeat until 'Sealed: false'."
    while true; do
        local key; read -rsp "Unseal key (blank = stop): " key; echo ""
        [[ -z "$key" ]] && break
        printf '%s' "$key" | docker exec -i "$n" vault operator unseal - 2>&1 \
            | grep -iE 'sealed|unseal progress|threshold' || true
        if docker exec "$n" vault status 2>/dev/null | grep -qiE '^Sealed[[:space:]]+false'; then
            success "Vault is unsealed."; audit "VAULT-UNSEAL" "container=$n"; break
        fi
    done
}

# Seal — emergency lockdown; blocks all secret access until unsealed again.
vault_seal() {
    local n; n=$(_vault_name) || return 1
    warn "Sealing Vault blocks ALL secret access until it's unsealed again."
    confirm "Seal Vault now?" || { info "Aborted."; return; }
    local token; token=$(_vault_token "$n") || return 1
    docker exec -e VAULT_TOKEN="$token" "$n" vault operator seal \
        && { success "Vault sealed."; audit "VAULT-SEAL" "container=$n"; } \
        || error "Seal failed."
}

# List the mounted secrets engines.
vault_secrets_list() {
    local n; n=$(_vault_name) || return 1
    local token; token=$(_vault_token "$n") || return 1
    docker exec -e VAULT_TOKEN="$token" "$n" vault secrets list
}

# List keys under a KV path.
vault_kv_list() {
    local n; n=$(_vault_name) || return 1
    local token; token=$(_vault_token "$n") || return 1
    local path; read -rp "KV path to list (e.g. secret/ or secret/app): " path; path=$(echo "$path" | xargs)
    [[ -z "$path" ]] && { info "Cancelled."; return; }
    docker exec -e VAULT_TOKEN="$token" "$n" vault kv list "$path"
}

# Read a secret. Values are MASKED (keys only) unless you confirm reveal — this
# runs in the menu / web terminal, so cleartext secrets are opt-in.
vault_kv_get() {
    local n; n=$(_vault_name) || return 1
    local token; token=$(_vault_token "$n") || return 1
    local path; read -rp "Secret path to read (e.g. secret/app/db): " path; path=$(echo "$path" | xargs)
    [[ -z "$path" ]] && { info "Cancelled."; return; }
    if confirm "Reveal secret VALUES in cleartext? (No = keys only)"; then
        docker exec -e VAULT_TOKEN="$token" "$n" vault kv get "$path"
    elif command -v jq >/dev/null 2>&1; then
        docker exec -e VAULT_TOKEN="$token" "$n" vault kv get -format=json "$path" 2>/dev/null \
            | jq -r '(.data.data // .data) | to_entries[] | "  \(.key) = ****"'
        info "Values masked (keys only). Re-run and choose reveal to see values."
    else
        warn "jq not installed — cannot mask values, so not printing the secret."
        info "Install jq for a masked view, or re-run and choose reveal."
    fi
}

# Audit snapshot: policies + auth methods + the current token's TTL/policies.
vault_audit() {
    local n; n=$(_vault_name) || return 1
    local token; token=$(_vault_token "$n") || return 1
    echo "== Policies =="
    docker exec -e VAULT_TOKEN="$token" "$n" vault policy list
    echo ""; echo "== Auth methods =="
    docker exec -e VAULT_TOKEN="$token" "$n" vault auth list
    echo ""; echo "== Current token =="
    docker exec -e VAULT_TOKEN="$token" "$n" vault token lookup
}

# --- Service Toolbox: per-service submenus (router hides absent services) ---

tb_general() {
    while true; do
        banner
        echo "TOOLBOX — GENERAL ($ENVIRONMENT)"
        echo "--------------------------------------------------------"
        echo "1. Shell Into a Container       interactive shell"
        echo "2. Run a Command in a Service   one-off exec"
        echo "3. Show Container Env (table)   live runtime env, secrets masked"
        echo "0. Back to Toolbox"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) shell_into_container ;;
            2) exec_in_service ;;
            3) container_env ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

tb_postgres() {
    while true; do
        banner
        echo "TOOLBOX — POSTGRES ($ENVIRONMENT)"
        echo "--------------------------------------------------------"
        echo "1. Reload Config                postgresql.conf + pg_hba (no restart)"
        echo "2. psql Shell"
        echo "3. List Databases"
        echo "4. Active Connections"
        echo "5. Database Sizes"
        echo "6. Table Sizes                  top tables by total size"
        echo "7. Long-Running Queries         active queries by duration"
        echo "8. Kill a Query                 terminate a backend pid"
        echo "9. Blocking Locks               who blocks whom"
        echo "0. Back to Toolbox"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) pg_reload ;;
            2) pg_shell ;;
            3) pg_list_dbs ;;
            4) pg_conns ;;
            5) pg_sizes ;;
            6) pg_table_sizes ;;
            7) pg_long_queries ;;
            8) pg_kill_query ;;
            9) pg_locks ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

tb_minio() {
    while true; do
        banner
        echo "TOOLBOX — MINIO ($ENVIRONMENT)"
        echo "--------------------------------------------------------"
        echo "1. List Buckets"
        echo "2. List Objects in Bucket       recursive"
        echo "3. Object Stat                  size · modified · metadata"
        echo "4. Disk Usage"
        echo "5. Admin Info"
        echo "6. Make Bucket"
        echo "7. Mirror Bucket -> Backup      one bucket -> .deploy-data/backups"
        echo "8. Empty Bucket                 delete all objects — irreversible"
        echo "9. Remove Bucket                delete bucket + contents — irreversible"
        echo "0. Back to Toolbox"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) minio_buckets ;;
            2) minio_ls ;;
            3) minio_stat ;;
            4) minio_du ;;
            5) minio_admin ;;
            6) minio_mkbucket ;;
            7) minio_mirror_bucket ;;
            8) minio_empty_bucket ;;
            9) minio_remove_bucket ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

tb_nginx() {
    while true; do
        banner
        echo "TOOLBOX — NGINX ($ENVIRONMENT)"
        echo "--------------------------------------------------------"
        echo "1. Test Config                  nginx -t"
        echo "2. Reload Config                nginx -s reload (tests first)"
        echo "0. Back to Toolbox"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) nginx_test ;;
            2) nginx_reload ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

tb_vault() {
    while true; do
        banner
        echo "TOOLBOX — VAULT ($ENVIRONMENT)"
        echo "--------------------------------------------------------"
        echo "1. Status                       sealed? · HA · storage · version"
        echo "2. Unseal                       enter key share(s) — needed after restart"
        echo "3. Seal                         emergency lockdown"
        echo "4. List Secrets Engines         vault secrets list"
        echo "5. List KV Path                 keys under a path"
        echo "6. Read Secret                  kv get (masked; reveal on confirm)"
        echo "7. Audit                        policies · auth methods · current token"
        echo "0. Back to Toolbox"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) vault_status ;;
            2) vault_unseal ;;
            3) vault_seal ;;
            4) vault_secrets_list ;;
            5) vault_kv_list ;;
            6) vault_kv_get ;;
            7) vault_audit ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

# Router: shows General always, plus any service group present in THIS compose.
# Presence is detected by grepping the RAW compose file (image names + telltale
# env keys) — instant, no daemon/container probing (so it can't hang).
menu_toolbox() {
    require_project
    while true; do
        banner
        echo "SERVICE TOOLBOX ($ENVIRONMENT)"
        echo "--------------------------------------------------------"
        echo "Grouped by service; only groups present in this compose are shown."
        echo "--------------------------------------------------------"
        local cats=() labels=() cf="$COMPOSE_FILE"
        cats+=(general); labels+=("General    shell · exec · container env")
        if grep -qiE 'postgres|POSTGRES_USER' "$cf" 2>/dev/null; then
            cats+=(postgres); labels+=("Postgres   reload · psql · sizes · queries · locks")
        fi
        if grep -qiE 'minio|MINIO_ROOT_USER' "$cf" 2>/dev/null; then
            cats+=(minio); labels+=("MinIO      buckets · objects · mirror · empty/remove")
        fi
        if grep -qiE 'nginx' "$cf" 2>/dev/null; then
            cats+=(nginx); labels+=("Nginx      test · reload")
        fi
        if grep -qiE 'vault|VAULT_ADDR' "$cf" 2>/dev/null; then
            cats+=(vault); labels+=("Vault      status · unseal/seal · secrets · audit")
        fi
        local i; for i in "${!cats[@]}"; do printf "%2d. %s\n" $((i + 1)) "${labels[$i]}"; done
        echo " 0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        [[ "$OPT" == "0" ]] && return
        if [[ "$OPT" =~ ^[0-9]+$ ]] && (( OPT >= 1 && OPT <= ${#cats[@]} )); then
            case "${cats[$((OPT - 1))]}" in
                general)  tb_general ;;
                postgres) tb_postgres ;;
                minio)    tb_minio ;;
                nginx)    tb_nginx ;;
                vault)    tb_vault ;;
            esac
        else
            error "Invalid option"; pause
        fi
    done
}

menu_service() {
    while true; do
        banner
        echo "SERVICE LIFECYCLE ($ENVIRONMENT) — pulling from: $([[ "$NETWORK_MODE" == "private" ]] && echo "Internal Registry ($REGISTRY_URL)" || echo "Docker Hub")"
        echo "--------------------------------------------------------"
        echo "Deploy  = start/create from the LOCAL image (no pull) — minimal disruption."
        echo "Update  = pull latest + migrate + force-recreate — applies new .env/compose"
        echo "          AND new image versions (the everyday 'apply my changes')."
        echo "Restart = process only — does NOT apply .env/compose changes."
        echo "Stop    = stop selected (kept, not removed). Full teardown -> Volumes."
        echo "New code on the open network -> Build > Build & Deploy."
        echo "--------------------------------------------------------"
        echo "Each verb prompts for services — press Enter to select ALL."
        echo "1. Deploy     start/create from local image (no pull)"
        echo "2. Update     pull + migrate + recreate (apply changes / new version)"
        echo "3. Restart    process only (no config/env apply)"
        echo "4. Stop       stop selected (kept, not removed)"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) deploy ;;
            2) update_stack ;;
            3) restart ;;
            4) stop ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

menu_status() {
    while true; do
        banner
        echo "STATUS & LOGS ($ENVIRONMENT) — observe only, no changes"
        echo "--------------------------------------------------------"
        echo " STATUS"
        echo " 1. Services Overview         all: image · ports · status · health"
        echo " 2. Service Details           one: ports · expose · volumes · env · resources"
        echo " 3. Health Check / Status"
        echo " 4. Live Dashboard            all services, auto-refresh"
        echo " 5. Resource Report           CPU/MEM/uptime snapshot"
        echo " LOGS   (live = stream; dump = save under logs/dumps/<service>/)"
        echo " 6. Live Logs                 all services"
        echo " 7. Live Logs                 single service"
        echo " 8. Dump Logs to File         all services"
        echo " 9. Dump Logs to File         single service"
        echo "10. View a Saved Dump         pick from list"
        echo " INSPECT"
        echo "11. Inspect Container         raw runtime inspect"
        echo "    (shell / exec / config reload live in Service Toolbox)"
        echo " 0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) services_overview ;;
            2) service_details ;;
            3) health_check ;;
            4) live_dashboard ;;
            5) resource_report ;;
            6) logs_all ;;
            7) logs_one ;;
            8) logs_dump_all ;;
            9) logs_dump_one ;;
            10) view_dump ;;
            11) container_inspect ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}


# --- Logs ---
logs_all() { require_project; dc logs -f || true; }

logs_one() {
    require_project
    local svc; svc=$(pick_service) || return 1
    dc logs -f "$svc" || true
}

# Container-log dumps live under logs/dumps/<service|_all>/ so single vs all
# is obvious and the newest is easy to find (timestamped names, sorted).
logs_dump_all() {
    require_project
    local ts out dir; ts=$(date +%Y%m%d_%H%M%S); dir="$LOG_DIR/dumps/_all"
    mkdir -p "$dir"; out="$dir/${ENVIRONMENT}_${ts}.log"
    dc logs --no-color --timestamps > "$out"
    success "Saved: $out"
}

logs_dump_one() {
    require_project
    local svc; svc=$(pick_service) || return 1
    local ts out dir; ts=$(date +%Y%m%d_%H%M%S); dir="$LOG_DIR/dumps/$svc"
    mkdir -p "$dir"; out="$dir/${ENVIRONMENT}_${ts}.log"
    dc logs --no-color --timestamps "$svc" > "$out"
    success "Saved: $out"
}

# Numbered picker over saved container-log dumps (newest first). Prints path.
pick_dump() {
    local files=() f
    while IFS= read -r f; do files+=("$f"); done \
        < <(find "$LOG_DIR/dumps" -type f -name '*.log' -printf '%T@\t%p\n' 2>/dev/null | sort -rn | cut -f2-)
    [[ ${#files[@]} -eq 0 ]] && { error "No saved dumps under $LOG_DIR/dumps yet." >&2; return 1; }
    echo "Select a saved dump (newest first):" >&2
    local i=1
    for f in "${files[@]}"; do
        printf "  %d. %-30s %8s  %s\n" "$i" "$(basename "$(dirname "$f")")/$(basename "$f")" \
            "$(du -h "$f" 2>/dev/null | cut -f1)" "$(date -r "$f" '+%Y-%m-%d %H:%M' 2>/dev/null)" >&2
        i=$((i + 1))
    done
    local n; read -rp "Enter number: " n >&2
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#files[@]} )) || { error "Invalid selection." >&2; return 1; }
    echo "${files[$((n - 1))]}"
}

view_dump() {
    require_project
    local f; f=$(pick_dump) || return 1
    if command -v less >/dev/null 2>&1; then "${PAGER:-less}" "$f"; else tail -n 200 "$f"; fi
}

# Show the single persistent ACTION log (build/push/deploy/promote history).
# This is the tool's audit trail, not container logs — lives in Housekeeping.
view_deploy_log() {
    require_project
    local f="$LOG_DIR/deploy.log"
    [[ -f "$f" ]] || { warn "No deploy.log yet ($f)."; return; }
    if command -v less >/dev/null 2>&1; then "${PAGER:-less}" +G "$f"; else tail -n 200 "$f"; fi
}


# --- Image Management ---
list_images() { docker images; }

# Collect *.tar.gz under $IMAGE_DIR (recursively — covers bundles/ and
# singles/ subfolders and any legacy files in the root) into the global
# ARCHIVES array, newest-first. Optional filter: "bundle" (name contains
# 'bundle'), "single" (name does NOT), "" (all).
_collect_archives() {
    ARCHIVES=()
    local filter="${1:-}" f
    while IFS= read -r f; do
        case "$filter" in
            bundle) [[ "$(basename "$f")" == *bundle* ]] || continue ;;
            single) [[ "$(basename "$f")" == *bundle* ]] && continue ;;
        esac
        ARCHIVES+=("$f")
    done < <(find "$IMAGE_DIR" -type f -name '*.tar.gz' -printf '%T@\t%p\n' 2>/dev/null | sort -rn | cut -f2-)
}

_print_archive_row() {   # $1=index (or empty for list) $2=path
    local idx="$1" f="$2"
    printf "%s%-44s %8s  %s\n" \
        "${idx:+  $idx. }" "$(basename "$f")" "$(du -h "$f" 2>/dev/null | cut -f1)" "$(date -r "$f" '+%Y-%m-%d %H:%M' 2>/dev/null)"
}

list_archives() {   # $1=title $2=filter
    require_project
    _collect_archives "$2"
    [[ ${#ARCHIVES[@]} -eq 0 ]] && { warn "No $1 under $IMAGE_DIR yet."; return; }
    echo "$1  ($IMAGE_DIR)"
    echo "--------------------------------------------------------"
    printf "%-44s %8s  %s\n" "FILE" "SIZE" "CREATED"
    echo "--------------------------------------------------------"
    local f; for f in "${ARCHIVES[@]}"; do _print_archive_row "" "$f"; done
}

# Numbered picker over archives; prints chosen FULL path (menu -> stderr).
pick_archive() {   # $1=filter
    _collect_archives "$1"
    [[ ${#ARCHIVES[@]} -eq 0 ]] && { error "No archives under $IMAGE_DIR — create/transfer one first." >&2; return 1; }
    echo "Select an archive (newest first):" >&2
    local i=1 f; for f in "${ARCHIVES[@]}"; do _print_archive_row "$i" "$f" >&2; i=$((i + 1)); done
    local n; read -rp "Enter number: " n >&2
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#ARCHIVES[@]} )) || { error "Invalid selection." >&2; return 1; }
    echo "${ARCHIVES[$((n - 1))]}"
}

list_bundles()       { list_archives "SAVED BUNDLES"          bundle; }
list_saved_images()  { list_archives "SAVED IMAGE TARS"       single; }
pick_bundle()        { pick_archive  bundle; }
pick_saved_image()   { pick_archive  single; }

# Delete any saved bundle/image tar, chosen from a list (no manual name).
delete_archive() {
    require_project
    local f; f=$(pick_archive "") || return 1
    confirm "Delete $(basename "$f") ($(du -h "$f" 2>/dev/null | cut -f1))? Irreversible." || { info "Aborted."; return; }
    rm -f "$f" && { success "Deleted $(basename "$f")."; audit "ARCHIVE-DELETE" "file=$(basename "$f")"; } || error "Delete failed."
}

# Bulk-delete saved archives by type (all bundles / all singles / everything).
# Lists what will go, confirms once, then removes — logging each file and a
# summary line so the deploy.log shows exactly what was cleared and when.
delete_all_archives() {
    require_project
    echo "Delete which saved archives?"
    echo "  1. All bundles"
    echo "  2. All single image tars"
    echo "  3. All (bundles + singles)"
    local c; read -rp "Select [Enter = cancel]: " c
    local filter title
    case "$c" in
        1) filter="bundle"; title="all bundles" ;;
        2) filter="single"; title="all single image tars" ;;
        3) filter="";       title="ALL saved archives" ;;
        *) info "Aborted."; return ;;
    esac
    _collect_archives "$filter"
    [[ ${#ARCHIVES[@]} -eq 0 ]] && { warn "Nothing to delete ($title)."; return; }
    echo "About to delete ${#ARCHIVES[@]} file(s):"
    local f total=0
    for f in "${ARCHIVES[@]}"; do echo "  - $(basename "$f") ($(du -h "$f" 2>/dev/null | cut -f1))"; done
    confirm "Delete these ${#ARCHIVES[@]} file(s)? Irreversible." || { info "Aborted."; return; }
    for f in "${ARCHIVES[@]}"; do
        if rm -f "$f"; then total=$((total + 1)); audit "ARCHIVE-DELETE" "file=$(basename "$f") scope=bulk"; fi
    done
    success "Deleted $total of ${#ARCHIVES[@]} file(s)."
    audit "ARCHIVE-DELETE-ALL" "scope=$title deleted=$total"
}

# Numbered picker over files in $BACKUP_DIR matching one or more globs.
# Prints the chosen full path (menu -> stderr). $1=patterns (space-sep) $2=label.
pick_backup_file() {
    local pat="$1" label="${2:-backup}" p x
    local files=()
    for p in $pat; do for x in "$BACKUP_DIR"/$p; do [[ -e "$x" ]] && files+=("$x"); done; done
    [[ ${#files[@]} -eq 0 ]] && { error "No $label found in $BACKUP_DIR." >&2; return 1; }
    echo "Select a $label:" >&2
    local i=1
    for x in "${files[@]}"; do
        printf "  %d. %-40s %8s  %s\n" "$i" "$(basename "$x")" "$(du -sh "$x" 2>/dev/null | cut -f1)" "$(date -r "$x" '+%Y-%m-%d %H:%M' 2>/dev/null)" >&2
        i=$((i + 1))
    done
    local n; read -rp "Enter number: " n >&2
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#files[@]} )) || { error "Invalid selection." >&2; return 1; }
    echo "${files[$((n - 1))]}"
}

# Numbered picker over local Docker images ("repo:tag"). Prints the choice.
pick_local_image() {
    local imgs=() x
    while IFS= read -r x; do [[ -n "$x" && "$x" != *"<none>"* ]] && imgs+=("$x"); done \
        < <(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | sort -u)
    [[ ${#imgs[@]} -eq 0 ]] && { error "No local images found." >&2; return 1; }
    echo "Select an image:" >&2
    local i=1; for x in "${imgs[@]}"; do echo "  $i. $x" >&2; i=$((i + 1)); done
    local n; read -rp "Enter number: " n >&2
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#imgs[@]} )) || { error "Invalid selection." >&2; return 1; }
    echo "${imgs[$((n - 1))]}"
}

# Numbered picker over Docker volumes (host-wide). Prints the chosen name.
pick_volume() {
    local vols=() v
    while IFS= read -r v; do [[ -n "$v" ]] && vols+=("$v"); done < <(docker volume ls -q 2>/dev/null)
    [[ ${#vols[@]} -eq 0 ]] && { error "No volumes found." >&2; return 1; }
    echo "Select a volume:" >&2
    local i=1; for v in "${vols[@]}"; do echo "  $i. $v" >&2; i=$((i + 1)); done
    local n; read -rp "Enter number: " n >&2
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#vols[@]} )) || { error "Invalid selection." >&2; return 1; }
    echo "${vols[$((n - 1))]}"
}

docker_image_info() {
    echo "ALL LOCAL IMAGES (this host, every project)"
    echo "--------------------------------------------------------"
    docker images
    echo ""
    echo "DISK USAGE SUMMARY"
    echo "--------------------------------------------------------"
    docker system df
    echo ""

    require_project
    echo "PER-SERVICE: EXPECTED (from compose) vs ACTUALLY PRESENT LOCALLY"
    echo "--------------------------------------------------------"
    printf "%-18s %-45s %-8s\n" "SERVICE" "EXPECTED REF" "PRESENT"
    echo "--------------------------------------------------------"
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        local ref; ref=$(get_service_image "$svc")
        if [[ -z "$ref" ]]; then
            printf "%-18s %-45s %-8s\n" "$svc" "<no image: in compose>" "-"
            continue
        fi
        if docker image inspect "$ref" >/dev/null 2>&1; then
            printf "%-18s %-45s %-8s\n" "$svc" "$ref" "YES"
        else
            printf "%-18s %-45s %-8s\n" "$svc" "$ref" "NO"
            local available; available=$(list_local_tags_for_repo "$ref")
            [[ -n "$available" ]] && echo "$available" | sed 's/^/      other local tag found: /'
        fi
    done < <(get_services)
}

# save_all_images [svc...] — bundles the given services' images, or ALL if none.
save_all_images() {
    require_project
    local svcs=("$@")
    if [[ ${#svcs[@]} -eq 0 ]]; then
        local s; while IFS= read -r s; do [[ -n "$s" ]] && svcs+=("$s"); done < <(get_services)
    fi
    open_run_log "bundle-save"
    local ts base bundle_dir; ts=$(date +%Y%m%d_%H%M%S)
    base="${ENVIRONMENT}_bundle_${ts}"
    bundle_dir="$BUNDLE_DIR/$base"
    mkdir -p "$bundle_dir"
    : > "$bundle_dir/manifest.tsv"   # svc<TAB>original_image_ref — read by bundle_to_registry on the other end
    logboth "Saving ${#svcs[@]} image(s) for bundle ($ENVIRONMENT)..."
    echo "--------------------------------------------------------"

    local saved=0 svc
    for svc in "${svcs[@]}"; do
        [[ -z "$svc" ]] && continue
        local ref; ref=$(get_service_image "$svc")
        [[ -z "$ref" ]] && { logboth "[$svc] skip — no image reference"; continue; }
        if docker image inspect "$ref" >/dev/null 2>&1; then
            local f="$bundle_dir/${ref//[:\/]/_}.tar.gz"
            # spinner shows the in-progress image; on completion a persistent
            # line stays so you can see which images are already done.
            ( docker save "$ref" | gzip > "$f" ) & spinner $! "Saving $svc ($ref)"
            if wait $!; then
                printf "%s\t%s\n" "$svc" "$ref" >> "$bundle_dir/manifest.tsv"
                saved=$((saved + 1))
                logboth "[$svc] ${C_GREEN}saved${C_RESET} $ref  (archive $(du -h "$f" 2>/dev/null | cut -f1))"
            else
                logboth "[$svc] ${C_RED}save FAILED${C_RESET} $ref"
            fi
        else
            logboth "[$svc] ${C_YELLOW}skip${C_RESET} — $ref not present locally"
            local available; available=$(list_local_tags_for_repo "$ref")
            [[ -n "$available" ]] && echo "$available" | sed 's/^/      other local tag: /'
        fi
    done

    if [[ $saved -eq 0 ]]; then
        error "0 images actually saved — refusing to create an empty bundle."
        error "Are the images built (Build menu) or pulled (Registry > Pull) locally first?"
        rm -rf "$bundle_dir"; RUN_LOG=""
        return 1
    fi

    local out="${bundle_dir}_${saved}img.tar.gz"
    echo "--------------------------------------------------------"
    ( tar -czf "$out" -C "$BUNDLE_DIR" "$base" ) & spinner $! "Compressing final bundle"
    wait $!
    rm -rf "$bundle_dir"
    logboth "Bundle: $(basename "$out")  ($saved image(s), total $(du -h "$out" 2>/dev/null | cut -f1))"
    success "Bundled: $(basename "$out")"
    audit "BUNDLE-SAVE" "file=$(basename "$out") images=$saved size=$(du -h "$out" 2>/dev/null | cut -f1)"
    RUN_LOG=""
    info "Contents:"
    tar -tzf "$out"   # so you can visually confirm it's not empty
    echo ""
    if confirm "Send this bundle to a server now (Remote Transfer)?"; then
        transfer_send "$out" bundle
    else
        info "Later: Remote Transfer > Send a Bundle, then Registry > Import Bundle on the far side."
    fi
}

bundle_to_registry() {
    local full; full=$(pick_bundle) || return 1
    local BUNDLE; BUNDLE=$(basename "$full")

    read -rp "Internal registry URL [${REGISTRY_URL:-none set}]: " input_url
    local target_registry="${input_url:-$REGISTRY_URL}"
    [[ -z "$target_registry" ]] && { error "Registry URL required."; return 1; }

    local tmp; tmp=$(mktemp -d)
    info "Extracting $BUNDLE ..."
    tar -xzf "$full" -C "$tmp"
    # Robust: take the single top-level dir the bundle extracted to (name-agnostic).
    local extracted_dir; extracted_dir=$(find "$tmp" -mindepth 1 -maxdepth 1 -type d | head -n1)
    [[ -z "$extracted_dir" ]] && extracted_dir="$tmp"

    local tar_files=()
    while IFS= read -r -d '' f; do tar_files+=("$f"); done \
        < <(find "$extracted_dir" -name '*.tar.gz' -print0)

    if [[ ${#tar_files[@]} -eq 0 ]]; then
        error "No .tar.gz image files found inside $BUNDLE — is this a valid bundle from Save ALL Images?"
        rm -rf "$tmp"
        return 1
    fi

    info "Loading ${#tar_files[@]} image(s) from bundle..."
    local loaded=0
    for f in "${tar_files[@]}"; do
        info "Loading $(basename "$f")"
        if gunzip -c "$f" | docker load; then
            loaded=$((loaded + 1))
        else
            warn "Failed to load $(basename "$f")"
        fi
    done
    if [[ $loaded -eq 0 ]]; then
        error "0 images actually loaded — cannot proceed to tag/push."
        rm -rf "$tmp"
        return 1
    fi

    if [[ ! -f "$extracted_dir/manifest.tsv" ]]; then
        error "No manifest.tsv in bundle — cannot retag reliably. Images were loaded but not pushed; retag manually."
        rm -rf "$tmp"
        return 1
    fi

    if [[ -n "${REGISTRY_USERNAME:-}" && -n "${REGISTRY_PASSWORD:-}" ]]; then
        echo "$REGISTRY_PASSWORD" | docker login "$target_registry" -u "$REGISTRY_USERNAME" --password-stdin \
            || { error "Login to $target_registry failed."; rm -rf "$tmp"; return 1; }
    else
        docker login "$target_registry"
    fi

    local failed=()
    while IFS=$'\t' read -r svc orig_ref; do
        [[ -z "$svc" ]] && continue
        local short="${orig_ref##*/}"
        local new_ref="${target_registry}/${short}"
        info "Tagging $orig_ref -> $new_ref"
        if ! docker tag "$orig_ref" "$new_ref"; then
            error "$svc: tag failed — $orig_ref not found locally (load may have failed silently)."
            failed+=("$svc")
            continue
        fi
        info "Pushing $new_ref ..."
        docker push "$new_ref" && success "$svc -> $new_ref" || failed+=("$svc")
    done < "$extracted_dir/manifest.tsv"

    rm -rf "$tmp"
    echo ""
    if [[ ${#failed[@]} -eq 0 ]]; then
        success "All images from bundle pushed to $target_registry."
        audit "BUNDLE-IMPORT" "file=$BUNDLE registry=$target_registry loaded=$loaded result=ok"
    else
        error "Failed: ${failed[*]}"
        audit "BUNDLE-IMPORT" "file=$BUNDLE registry=$target_registry failed=${failed[*]}"
    fi
}

load_all_images() {
    require_project
    local full; full=$(pick_bundle) || return 1
    local BUNDLE; BUNDLE=$(basename "$full")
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
    local img; img=$(pick_local_image) || return 1
    confirm "Remove $img ?" && docker rmi "$img"
}

menu_images() {
    while true; do
        banner
        echo "IMAGE MANAGEMENT"
        echo "--------------------------------------------------------"
        echo "Bundles (Save ALL) live in images/bundles, single tars in"
        echo "images/singles. Save ALL is the offline-transfer start; on the"
        echo "far side use Registry > Import Bundle -> Registry to push."
        echo "--------------------------------------------------------"
        echo " LIST"
        echo " 1. List Images (local docker)"
        echo " 2. List Saved Bundles         transfer bundles (size + date)"
        echo " 3. List Saved Image Tars      single saved images (size + date)"
        echo " SAVE / LOAD"
        echo " 4. Save Image(s) -> Bundle    pick services (Enter = all)"
        echo " 5. Load a Bundle              load all images from a bundle"
        echo " 6. Load Image Tar(s)          pick saved single tar(s)"
        echo " DELETE"
        echo " 7. Delete Saved Bundle/Image  pick from list — irreversible"
        echo " 8. Delete ALL Saved (by type) bundles / singles / all — irreversible"
        echo " DOCKER IMAGES"
        echo " 9. Remove Docker Image        pick from list — irreversible"
        echo "10. Docker Image Info          expected vs actual per service"
        echo " 0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) list_images ;;
            2) list_bundles ;;
            3) list_saved_images ;;
            4) save_images_bundle ;;
            5) load_all_images ;;
            6) load_selected_tars ;;
            7) delete_archive ;;
            8) delete_all_archives ;;
            9) remove_image ;;
            10) docker_image_info ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}


# --- Database Migrations (Flyway) ---
run_flyway() {
    need_project_env || return 1
    if ! get_services | grep -qx flyway; then
        error "No 'flyway' service in this compose ($COMPOSE_FILE) — nothing to run."
        return 1
    fi
    local build_flag=""
    [[ -n "$(get_build_context_dockerfile_for flyway)" ]] && build_flag="--build"
    info "Running: flyway $*"
    dc --env-file "$ENV_FILE" run --rm $build_flag flyway "$@"
}

flyway_clean() {
    warn "'flyway clean' DROPS every object in the schema — all data is lost."
    confirm "Really run flyway clean on $ENVIRONMENT?" || return
    confirm "This is irreversible. Are you absolutely sure?" || return
    run_flyway clean
}

menu_flyway() {
    while true; do
        banner
        echo "DATABASE MIGRATIONS — FLYWAY ($ENVIRONMENT)"
        echo "--------------------------------------------------------"
        echo "Drives the 'flyway' service. On the open network the image is"
        echo "rebuilt each run so new .sql files apply — no manual commands."
        echo "--------------------------------------------------------"
        echo "1. Migrate            apply all pending migrations"
        echo "2. Info / Status      applied vs pending"
        echo "3. Validate           applied migrations match the .sql files"
        echo "4. Repair             fix schema history after a failed migrate"
        echo "5. Baseline           mark an existing DB as baselined"
        echo "6. Clean              DROP everything — irreversible"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) run_flyway migrate ;;
            2) run_flyway info ;;
            3) run_flyway validate ;;
            4) run_flyway repair ;;
            5) run_flyway baseline ;;
            6) flyway_clean ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}


# --- Database & Storage ---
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
    ( docker exec "$name" sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' | gzip > "$out" ) & spinner $! "pg_dump $svc"
    if wait $!; then success "Backup saved: $out"; else error "Backup failed."; rm -f "$out"; fi
}

db_restore() {
    require_project
    local svc; svc=$(pick_service) || return 1
    is_postgres_service "$svc" || { error "$svc does not look like a Postgres container."; return 1; }
    local name; name=$(get_container_name "$svc")
    local full; full=$(pick_backup_file '*.sql.gz' 'database backup') || return 1
    warn "TRUE point-in-time restore: the current schema + data in '$svc' are"
    warn "DROPPED first, then replaced by the backup. For a fully clean restore,"
    warn "stop the app services first (open connections are terminated anyway)."
    confirm "Wipe current DB and restore $(basename "$full")?" || { info "Aborted."; return; }

    info "Resetting schema (terminating connections, dropping current objects)..."
    docker exec -i "$name" sh -c '
        psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 \
          -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid();" \
          -c "DROP SCHEMA IF EXISTS public CASCADE;" \
          -c "CREATE SCHEMA public;"' \
        || { error "Could not reset schema — aborting (nothing restored)."; return 1; }

    ( gunzip -c "$full" | docker exec -i "$name" sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1' >/dev/null ) & spinner $! "Restoring into $svc"
    if wait $!; then
        success "Restore complete — '$svc' now matches $(basename "$full")."
        audit "DB-RESTORE" "svc=$svc file=$(basename "$full")"
    else
        error "Restore failed (schema was reset — re-run with a good backup)."
    fi
}

minio_backup() {
    require_project
    local svc; svc=$(find_minio_service)
    if [[ -z "$svc" ]]; then
        warn "Could not auto-detect a MinIO service (looked for MINIO_ROOT_USER env var)."
        svc=$(select_service)
        [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
        is_minio_service "$svc" || { error "$svc does not look like a MinIO container."; return 1; }
    fi
    local name; name=$(get_container_name "$svc")
    local root_user root_pass network
    root_user=$(docker exec "$name" printenv MINIO_ROOT_USER 2>/dev/null)
    root_pass=$(docker exec "$name" printenv MINIO_ROOT_PASSWORD 2>/dev/null)
    network=$(docker inspect "$name" -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}' | head -n1)

    local ts out; ts=$(date +%Y%m%d_%H%M%S); out="$BACKUP_DIR/minio_${ENVIRONMENT}_${ts}"
    mkdir -p "$out"

    info "Mirroring MinIO ($svc) -> $out"
    info "(mc mirror gives per-file progress — please wait, this can take a while for large buckets)"
    docker run --rm --network "$network" \
        -v "$out:/backup" \
        -e MC_HOST_myminio="http://${root_user}:${root_pass}@${svc}:9000" \
        minio/mc mirror --overwrite myminio /backup

    if [[ -z "$(ls -A "$out" 2>/dev/null)" ]]; then
        error "Nothing was mirrored — bucket empty, or connection/credentials failed."
        rm -rf "$out"
        return 1
    fi
    success "MinIO backup complete: $out"
}

minio_restore() {
    require_project
    local svc; svc=$(pick_service) || return 1
    is_minio_service "$svc" || { error "$svc does not look like a MinIO container."; return 1; }
    local name; name=$(get_container_name "$svc")

    local full; full=$(pick_backup_file 'minio_*/' 'MinIO backup folder') || return 1
    local FOLDER; FOLDER=$(basename "$full")
    confirm "This writes all objects from $FOLDER into $svc, overwriting any that already exist. Continue?" || return

    local root_user root_pass network
    root_user=$(docker exec "$name" printenv MINIO_ROOT_USER 2>/dev/null)
    root_pass=$(docker exec "$name" printenv MINIO_ROOT_PASSWORD 2>/dev/null)
    network=$(docker inspect "$name" -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}' | head -n1)

    info "Restoring into $svc (please wait, this can take a while)..."
    docker run --rm --network "$network" \
        -v "$full:/backup" \
        -e MC_HOST_myminio="http://${root_user}:${root_pass}@${svc}:9000" \
        minio/mc mirror --overwrite /backup myminio \
        && success "Restore complete." || error "Restore failed."
}

vault_backup() {
    require_project
    local svc; svc=$(find_vault_service)
    if [[ -z "$svc" ]]; then
        warn "Could not auto-detect a Vault service (looked for VAULT_ADDR env var)."
        svc=$(select_service)
        [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
        is_vault_service "$svc" || { error "$svc does not look like a Vault container."; return 1; }
    fi
    local name; name=$(get_container_name "$svc")
    local token; token=$(docker exec "$name" printenv VAULT_TOKEN 2>/dev/null)
    [[ -z "$token" ]] && { read -rsp "Vault token (needs snapshot capability): " token; echo ""; }
    [[ -z "$token" ]] && { error "A Vault token is required to take a snapshot."; return 1; }

    local ts out; ts=$(date +%Y%m%d_%H%M%S); out="$BACKUP_DIR/vault_${ENVIRONMENT}_${ts}.snap"
    info "Taking Vault Raft snapshot from $svc ($name) -> $out"
    if docker exec -e VAULT_TOKEN="$token" "$name" \
            vault operator raft snapshot save /tmp/vault-backup.snap \
       && docker cp "$name:/tmp/vault-backup.snap" "$out"; then
        docker exec "$name" rm -f /tmp/vault-backup.snap 2>/dev/null
        success "Vault snapshot saved: $out"
    else
        error "Vault snapshot failed (is storage = integrated/raft, and the token valid?)."
        rm -f "$out"
        return 1
    fi
}

vault_restore() {
    require_project
    local svc; svc=$(pick_service) || return 1
    is_vault_service "$svc" || { error "$svc does not look like a Vault container."; return 1; }
    local name; name=$(get_container_name "$svc")
    local full; full=$(pick_backup_file 'vault_*.snap' 'Vault snapshot') || return 1
    local FILE; FILE=$(basename "$full")
    local token; token=$(docker exec "$name" printenv VAULT_TOKEN 2>/dev/null)
    [[ -z "$token" ]] && { read -rsp "Vault token: " token; echo ""; }
    [[ -z "$token" ]] && { error "A Vault token is required."; return 1; }
    confirm "This OVERWRITES Vault state in $svc with $FILE. Continue?" || return
    info "Restoring Vault snapshot (please wait)..."
    if docker cp "$full" "$name:/tmp/vault-restore.snap" \
       && docker exec -e VAULT_TOKEN="$token" "$name" \
            vault operator raft snapshot restore -force /tmp/vault-restore.snap; then
        docker exec "$name" rm -f /tmp/vault-restore.snap 2>/dev/null
        success "Vault restore complete."
    else
        error "Vault restore failed."
        return 1
    fi
}

# --- Volume Management ---
list_volumes() { docker volume ls; }

inspect_volume() {
    local vol; vol=$(pick_volume) || return 1
    docker volume inspect "$vol" 2>/dev/null || error "Not found."
}

remove_volume() {
    local vol; vol=$(pick_volume) || return 1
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
        echo "--------------------------------------------------------"
        echo "Volumes hold persistent data (DB files, uploads). Removing one"
        echo "deletes that data. Lists ALL volumes host-wide, not just this"
        echo "project — double-check the name before removing anything."
        echo "--------------------------------------------------------"
        echo "1. List Volumes"
        echo "2. Inspect Volume"
        echo "3. Remove Volume                   deletes its data — irreversible"
        echo "4. Compose Down + Remove Volumes   deletes ALL data — irreversible"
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

has_systemctl() { command -v systemctl >/dev/null 2>&1; }


# --- Docker Host Management ---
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

force_kill_container() {
    local name; name=$(select_any_container false)
    [[ -z "$name" ]] && { error "Invalid selection."; return 1; }
    warn "SIGKILL is sent immediately — no graceful shutdown, no cleanup handlers run."
    confirm "Force kill '$name'?" || return
    docker kill "$name" && success "$name killed." || error "Failed to kill $name."
}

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

force_remove_container() {
    local name; name=$(select_any_container true)
    [[ -z "$name" ]] && { error "Invalid selection."; return 1; }
    warn "This force-removes '$name' (running containers are killed first, no graceful stop)."
    confirm "Force remove '$name'?" || return
    docker rm -f "$name" && success "$name removed." || error "Failed to remove $name."
}

menu_system() {
    while true; do
        banner
        echo "SYSTEM & HOST"
        echo "--------------------------------------------------------"
        echo "Action Log = this tool's own audit trail. CLEANUP prunes Docker"
        echo "data. DAEMON + FORCE-KILL are HOST-WIDE — they affect ALL containers"
        echo "on this host, every project. Double-check before confirming."
        echo "--------------------------------------------------------"
        echo " ACTION LOG"
        echo " 1. View Action Log            deploy.log (audit trail)"
        echo " CLEANUP"
        echo " 2. Docker Disk Usage"
        echo " 3. Cleanup                    prune unused Docker data (host-wide)"
        echo " 4. Clean Old Data             logs/backups/bundles by age"
        echo " DAEMON  (host-wide)"
        echo " 5. Docker Daemon Status"
        echo " 6. Start Docker Daemon"
        echo " 7. Stop Docker Daemon         host-wide"
        echo " 8. Restart Docker Daemon      host-wide"
        echo " 9. Enable Docker on Boot"
        echo "10. Show Docker Daemon Logs"
        echo "11. Show Daemon Config         /etc/docker/daemon.json"
        echo " FORCE-KILL  (host-wide)"
        echo "12. Force Kill a Container     host-wide"
        echo "13. Force Kill ALL Containers  host-wide — irreversible"
        echo "14. Force Remove a Container   host-wide"
        echo " 0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) view_deploy_log ;;
            2) disk_usage ;;
            3) cleanup ;;
            4) clean_old_deploy_data ;;
            5) docker_daemon_status ;;
            6) docker_daemon_start ;;
            7) docker_daemon_stop ;;
            8) docker_daemon_restart ;;
            9) docker_daemon_enable ;;
            10) docker_daemon_logs ;;
            11) show_daemon_config ;;
            12) force_kill_container ;;
            13) force_kill_all_containers ;;
            14) force_remove_container ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}


# --- Live Dashboard ---
live_dashboard() {
    require_project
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

clean_old_deploy_data() {
    require_project
    read -rp "Delete files older than how many days? [30]: " days
    days="${days:-30}"
    if ! [[ "$days" =~ ^[0-9]+$ ]]; then
        error "Enter a number of days."
        return 1
    fi

    info "Files older than $days day(s) in .deploy-data/:"
    echo ""
    local found
    found=$(find "$LOG_DIR" "$BACKUP_DIR" "$IMAGE_DIR" -type f -mtime "+$days" 2>/dev/null)
    if [[ -z "$found" ]]; then
        success "Nothing older than $days day(s) — nothing to clean."
        return
    fi
    echo "$found"
    echo ""
    local count; count=$(echo "$found" | wc -l)
    confirm "Delete these $count file(s)? This cannot be undone." || return
    echo "$found" | xargs rm -f
    success "Deleted $count file(s)."
}

# --- Full Backup & Restore ---
full_backup() {
    require_project
    get_version
    local ts workdir out
    ts=$(date +%Y%m%d_%H%M%S)
    workdir=$(mktemp -d)
    mkdir -p "$workdir"/{images,database,logs,env,compose}

    info "Saving images (no progress bar — please wait, can take a few minutes total)..."
    while IFS= read -r svc; do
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
    local full; full=$(pick_backup_file 'backup_*.zip backup_*.tar.gz' 'full backup') || return 1
    local FILE; FILE=$(basename "$full")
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
        echo "BACKUPS & RESTORE ($ENVIRONMENT)"
        echo "--------------------------------------------------------"
        echo "Per-service (1-6) auto-detect: Postgres (POSTGRES_USER), MinIO"
        echo "(MINIO_ROOT_USER), Vault (VAULT_ADDR). Restores pick from a list."
        echo "Full (7-8) = everything (images+DB+env+compose) in one archive;"
        echo "contains secrets, store securely. Backups -> $BACKUP_DIR"
        echo "--------------------------------------------------------"
        echo " DATABASE  (Postgres)"
        echo "1. Backup Database    pg_dump"
        echo "2. Restore Database   overwrites current data — irreversible"
        echo " OBJECT STORAGE  (MinIO)"
        echo "3. Backup MinIO       object storage (KYC documents)"
        echo "4. Restore MinIO      overwrites matching objects"
        echo " SECRETS  (Vault)"
        echo "5. Backup Vault       Raft snapshot"
        echo "6. Restore Vault      overwrites current state — irreversible"
        echo " FULL PROJECT  (everything in one archive)"
        echo "7. Full Project Backup"
        echo "8. Full Project Restore   overwrites DB/config — irreversible"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) db_backup ;;
            2) db_restore ;;
            3) minio_backup ;;
            4) minio_restore ;;
            5) vault_backup ;;
            6) vault_restore ;;
            7) full_backup ;;
            8) full_restore ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

# --- Remote Transfer (SFTP/SCP) ---
# Move files (image bundles, backups, anything) host->server or server->host
# over SSH. Only .pem key PATHS are stored; passwords are never saved.

servers_ensure_file() {
    [[ -f "$SERVERS_FILE" ]] || printf '# name,host,user,port,keypath,project_root,transport  (keypath blank = password each time; project_root e.g. /opt/p9ekyc; transport = registry|bundle, default registry)\n' > "$SERVERS_FILE"
}

# Parse one saved-server CSV line into named vars in the CALLER's scope. The 7th
# field (transport) is optional for back-compat with pre-orchestration entries;
# a blank/missing value defaults to "registry".
#   parse_server "<csv>"  ->  sets S_NAME S_HOST S_USER S_PORT S_KEY S_ROOT S_TRANSPORT
parse_server() {
    IFS=',' read -r S_NAME S_HOST S_USER S_PORT S_KEY S_ROOT S_TRANSPORT <<< "$1"
    S_TRANSPORT="${S_TRANSPORT:-registry}"
    S_ROOT="${S_ROOT%/}"
}

# Build the ssh option array for a parsed server into the named array (caller
# passes the array name). Mirrors transfer_send's opts (accept-new host key,
# key file, port, connect timeout). Use as: _ssh_opts_into MYOPTS
_ssh_opts_into() {
    local -n _o="$1"
    _o=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)
    [[ -n "$S_KEY" ]]  && _o+=(-i "$S_KEY")
    [[ -n "$S_PORT" ]] && _o+=(-p "$S_PORT")   # ssh uses -p
}

# Run a command on a saved server over SSH; streams output, returns the remote
# exit code. $1 = server CSV line, $2 = remote command string. With a .pem key
# it's non-interactive; password auth prompts once per call (prefer keys).
remote_exec() {
    local csv="$1" cmd="$2"
    parse_server "$csv"
    local opts; _ssh_opts_into opts
    ssh -n "${opts[@]}" "${S_USER}@${S_HOST}" "$cmd"
}

# Capture a remote command's stdout into a variable (quiet; errors -> empty).
# Used by env propagation to fetch the tier's compose + .env. Returns ssh's rc.
remote_capture() {
    local csv="$1" cmd="$2"
    parse_server "$csv"
    local opts; _ssh_opts_into opts
    ssh -n "${opts[@]}" "${S_USER}@${S_HOST}" "$cmd" 2>/dev/null
}

# Write a local file to a remote path (pipes over ssh; creates/overwrites atomically
# enough for a .env). $1=csv $2=localfile $3=remotepath. Returns ssh rc.
remote_put_file() {
    parse_server "$1"
    local opts; _ssh_opts_into opts
    ssh "${opts[@]}" "${S_USER}@${S_HOST}" "cat > '$3'" < "$2"
}

# --- env value helpers (shared by env propagation) ---
_env_val() { grep -E "^[[:space:]]*$1=" "$2" 2>/dev/null | head -n1 | cut -d= -f2-; }
_env_has() { grep -qE "^[[:space:]]*$1=" "$2" 2>/dev/null; }
_env_mask() { case "$1" in *PASSWORD|*SECRET|*KEY|*TOKEN|*PASS) echo "****";; *) echo "$2";; esac; }

# Propagate env vars from the UAT master .env to selected tier(s). For each tier
# it reads THAT tier's OWN compose (over SSH) to learn which keys it needs — this
# is the fix for the single-UAT-compose vs 3-tier-split mismatch. Only needed keys
# are pushed (other tiers' secrets never land on the box). $1 = dryrun | apply.
orch_env_sync() {
    local mode="${1:-dryrun}"
    need_project_env || return 1                 # local master .env must exist
    local servers; servers=$(pick_servers) || return 1
    local csv
    while IFS= read -r csv; do
        [[ -z "$csv" ]] && continue
        parse_server "$csv"
        echo ""; info "== Tier: $S_NAME ($S_USER@$S_HOST:$S_ROOT) =="
        local tc te; tc=$(mktemp); te=$(mktemp)
        remote_capture "$csv" "cat '$S_ROOT/docker-compose.yml'" > "$tc"
        if [[ ! -s "$tc" ]]; then
            error "  Cannot read $S_ROOT/docker-compose.yml on $S_NAME (unreachable or missing) — skipped."
            rm -f "$tc" "$te"; continue
        fi
        remote_capture "$csv" "cat '$S_ROOT/.env' 2>/dev/null" > "$te"   # may be empty

        local needed; needed=$(grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*' "$tc" | sed 's/^\${//' | sort -u)
        local adds=() conflicts=() same=() nomaster=() k mval tval
        while IFS= read -r k; do
            [[ -z "$k" ]] && continue
            if ! _env_has "$k" "$ENV_FILE"; then nomaster+=("$k"); continue; fi
            mval=$(_env_val "$k" "$ENV_FILE")
            if ! _env_has "$k" "$te"; then adds+=("$k")
            else tval=$(_env_val "$k" "$te"); [[ "$tval" == "$mval" ]] && same+=("$k") || conflicts+=("$k"); fi
        done <<< "$needed"

        printf "  needs %s key(s) | ADD %s | CONFLICT %s | SAME %s\n" \
            "$(echo "$needed" | grep -c .)" "${#adds[@]}" "${#conflicts[@]}" "${#same[@]}"
        [[ ${#nomaster[@]} -gt 0 ]] && warn "  NOT IN MASTER .env (add these to UAT first): ${nomaster[*]}"
        if [[ ${#adds[@]} -gt 0 || ${#conflicts[@]} -gt 0 ]]; then
            echo "  proposed (secrets masked):"
            for k in "${adds[@]}";      do printf "    + %-28s %s\n" "$k" "$(_env_mask "$k" "$(_env_val "$k" "$ENV_FILE")")"; done
            for k in "${conflicts[@]}"; do printf "    ~ %-28s tier:%s -> master:%s\n" "$k" "$(_env_mask "$k" "$(_env_val "$k" "$te")")" "$(_env_mask "$k" "$(_env_val "$k" "$ENV_FILE")")"; done
        fi

        if [[ "$mode" == "dryrun" ]]; then rm -f "$tc" "$te"; continue; fi
        if [[ ${#adds[@]} -eq 0 && ${#conflicts[@]} -eq 0 ]]; then
            success "  Nothing to change on $S_NAME."; rm -f "$tc" "$te"; continue
        fi

        # Explicit choice — never silently overwrite. If there are differing values
        # the user picks: add-only (safe) vs add + override.
        local do_conflicts=0
        if [[ ${#conflicts[@]} -gt 0 ]]; then
            echo "  How should I apply to $S_NAME's .env?"
            echo "    1. Add the ${#adds[@]} MISSING key(s) only — keep existing values as-is"
            echo "    2. Add missing + OVERRIDE the ${#conflicts[@]} differing value(s) with UAT's"
            echo "    0. Skip this tier"
            local ch; read -rp "  Choose [1/2/0]: " ch </dev/tty
            case "$ch" in
                1) do_conflicts=0 ;;
                2) do_conflicts=1 ;;
                *) info "  Skipped $S_NAME."; rm -f "$tc" "$te"; continue ;;
            esac
        else
            confirm "  Add the ${#adds[@]} missing key(s) to $S_NAME's .env?" || { info "  Skipped $S_NAME."; rm -f "$tc" "$te"; continue; }
        fi

        local merged; merged=$(mktemp); cp "$te" "$merged"
        for k in "${adds[@]}"; do printf '%s=%s\n' "$k" "$(_env_val "$k" "$ENV_FILE")" >> "$merged"; done
        if [[ $do_conflicts -eq 1 ]]; then
            for k in "${conflicts[@]}"; do
                grep -vE "^[[:space:]]*$k=" "$merged" > "$merged.t" && mv "$merged.t" "$merged"
                printf '%s=%s\n' "$k" "$(_env_val "$k" "$ENV_FILE")" >> "$merged"
            done
        fi
        local ts; ts=$(date +%Y%m%d_%H%M%S)
        remote_exec "$csv" "cp '$S_ROOT/.env' '$S_ROOT/.env.bak.$ts' 2>/dev/null || true"
        if remote_put_file "$csv" "$merged" "$S_ROOT/.env"; then
            success "  Updated $S_NAME:.env (backup .env.bak.$ts) — added ${#adds[@]}$([[ $do_conflicts -eq 1 ]] && echo ", overwrote ${#conflicts[@]}")."
            audit "ENV-PROPAGATE" "tier=$S_NAME add=${#adds[@]} overwrite=$([[ $do_conflicts -eq 1 ]] && echo ${#conflicts[@]} || echo 0)"
            info "  Next: Release to $S_NAME (or Update locally there) to apply the new values."
        else
            error "  Failed to write .env on $S_NAME."
        fi
        rm -f "$tc" "$te" "$merged"
    done <<< "$servers"
}

# Map an artifact type to its path UNDER a remote project root, mirroring the
# LOCAL .deploy-data layout (BUNDLE_DIR/SINGLE_DIR/BACKUP_DIR) so the far side's
# Import Bundle / Restore menus find the file with no manual moves. Unknown
# types land in the project root itself.
remote_path_for() {   # $1=type  $2=project_root
    local root="${2%/}"
    case "$1" in
        bundle) echo "$root/.deploy-data/images/bundles" ;;
        single) echo "$root/.deploy-data/images/singles" ;;
        backup) echo "$root/.deploy-data/backups" ;;
        *)      echo "$root" ;;
    esac
}

# Guided add — validates and appends one clean CSV line (no hand-editing).
# Verify a saved-server line points at a usable project root — docker-compose.yml
# present (required for Release/Env orchestration), .env recommended. Non-fatal:
# prints findings; returns 0 if compose found, 1 if missing/unreachable/auth-fail.
server_verify_root() {   # $1 = server csv
    parse_server "$1"
    info "Checking $S_ROOT on $S_HOST for docker-compose.yml ..."
    if remote_exec "$1" "test -f '$S_ROOT/docker-compose.yml'" >/dev/null 2>&1; then
        success "  Found docker-compose.yml in $S_ROOT."
        remote_exec "$1" "test -f '$S_ROOT/.env'" >/dev/null 2>&1 \
            && success "  Found .env." \
            || warn "  .env not found in $S_ROOT — Env Propagate / Release will need it."
        return 0
    fi
    warn "  No docker-compose.yml in $S_ROOT on $S_HOST (or unreachable / auth failed)."
    return 1
}

servers_add() {
    servers_ensure_file
    local name host user port key dest
    read -rp "Name/label (e.g. prod-admin): " name; name=$(echo "$name" | tr -d ',' | xargs)
    [[ -z "$name" ]] && { error "Name required."; return 1; }
    read -rp "Host (IP or DNS): " host; host=$(echo "$host" | tr -d ', ')
    [[ -z "$host" ]] && { error "Host required."; return 1; }
    read -rp "SSH user (e.g. ec2-user / ubuntu): " user; user=$(echo "$user" | tr -d ', ')
    [[ -z "$user" ]] && { error "User required."; return 1; }
    read -rp "SSH port [22]: " port; port=$(echo "$port" | tr -cd '0-9'); port="${port:-22}"
    read -rp "Path to .pem key (blank = ask password each time): " key; key=$(echo "$key" | xargs)
    if [[ -n "$key" ]]; then
        command -v cygpath >/dev/null 2>&1 && key=$(cygpath -u "$key" 2>/dev/null || echo "$key")
        [[ -f "$key" ]] || { error "Key file not found: $key"; return 1; }
    fi
    read -rp "Remote PROJECT ROOT (folder with docker-compose.yml / .deploy-data, e.g. /opt/p9ekyc): " dest; dest=$(echo "$dest" | tr -d ',' | xargs)
    [[ -z "$dest" ]] && { error "Project root required."; return 1; }
    local transport
    read -rp "Image transport for releases — registry | bundle [registry]: " transport
    transport=$(echo "$transport" | tr -d ', ' | tr '[:upper:]' '[:lower:]')
    [[ "$transport" == "bundle" ]] || transport="registry"
    local _csv="$name,$host,$user,$port,$key,$dest,$transport"
    if ! server_verify_root "$_csv"; then
        confirm "Save this server anyway?" || { info "Not saved."; return 1; }
    fi
    printf '%s,%s,%s,%s,%s,%s,%s\n' "$name" "$host" "$user" "$port" "$key" "$dest" "$transport" >> "$SERVERS_FILE"
    success "Added server '$name' ($user@$host:$port) — transport: $transport."
    [[ -z "$key" ]] && warn "No key set — you'll be asked for a password on each transfer."
}

servers_list() {
    servers_ensure_file
    local rows; rows=$(grep -vE '^\s*(#|$)' "$SERVERS_FILE")
    [[ -z "$rows" ]] && { info "No servers saved yet (add one)."; return; }
    printf "%-16s %-26s %-6s %-8s %-9s %s\n" "NAME" "USER@HOST" "PORT" "AUTH" "TRANSPORT" "PROJECT ROOT"
    echo "--------------------------------------------------------"
    local name host user port key dest transport
    while IFS=',' read -r name host user port key dest transport; do
        [[ -z "$name" || "$name" == \#* ]] && continue
        printf "%-16s %-26s %-6s %-8s %-9s %s\n" "$name" "$user@$host" "$port" "$([[ -n "$key" ]] && echo key || echo password)" "${transport:-registry}" "$dest"
    done <<< "$rows"
}

servers_remove() {
    servers_ensure_file
    local lines=() l
    while IFS= read -r l; do [[ -n "$l" && "$l" != \#* ]] && lines+=("$l"); done < <(grep -vE '^\s*(#|$)' "$SERVERS_FILE")
    [[ ${#lines[@]} -eq 0 ]] && { warn "No servers to remove."; return; }
    echo "Select a server to remove:"; local i=1
    for l in "${lines[@]}"; do echo "  $i. ${l%%,*} (${l#*,})" ; i=$((i+1)); done
    local n; read -rp "Enter number: " n
    [[ "$n" =~ ^[0-9]+$ ]] && (( n>=1 && n<=${#lines[@]} )) || { error "Invalid selection."; return 1; }
    local target="${lines[$((n-1))]}"
    confirm "Remove '${target%%,*}'?" || { info "Aborted."; return; }
    cp "$SERVERS_FILE" "$SERVERS_FILE.bak.$(date +%Y%m%d_%H%M%S)" 2>/dev/null
    grep -vxF "$target" "$SERVERS_FILE" > "$SERVERS_FILE.tmp" && mv "$SERVERS_FILE.tmp" "$SERVERS_FILE"
    success "Removed ${target%%,*}."
}

# Edit an existing server in place — pick one, re-prompt each field (Enter keeps
# current), re-verify the project root, then replace the line (backup kept).
servers_edit() {
    servers_ensure_file
    local lines=() l
    while IFS= read -r l; do [[ -n "$l" && "$l" != \#* ]] && lines+=("$l"); done < <(grep -vE '^\s*(#|$)' "$SERVERS_FILE")
    [[ ${#lines[@]} -eq 0 ]] && { warn "No servers to edit."; return; }
    echo "Select a server to edit:"; local i=1
    for l in "${lines[@]}"; do echo "  $i. ${l%%,*}"; i=$((i + 1)); done
    local n; read -rp "Enter number: " n
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#lines[@]} )) || { error "Invalid selection."; return 1; }
    local old="${lines[$((n - 1))]}"
    local cn ch cu cp ck cr ct; IFS=',' read -r cn ch cu cp ck cr ct <<< "$old"; ct="${ct:-registry}"

    echo "Editing '$cn' — press Enter to keep the current value."
    local name host user port key dest transport
    read -rp "Name [$cn]: " name; name=$(echo "${name:-$cn}" | tr -d ',' | xargs)
    read -rp "Host [$ch]: " host; host=$(echo "${host:-$ch}" | tr -d ', ')
    read -rp "SSH user [$cu]: " user; user=$(echo "${user:-$cu}" | tr -d ', ')
    read -rp "SSH port [$cp]: " port; port=$(echo "$port" | tr -cd '0-9'); port="${port:-$cp}"
    read -rp "Path to .pem key [${ck:-none}]: " key; key=$(echo "${key:-$ck}" | xargs)
    if [[ -n "$key" ]]; then
        command -v cygpath >/dev/null 2>&1 && key=$(cygpath -u "$key" 2>/dev/null || echo "$key")
        [[ -f "$key" ]] || warn "Key file not found: $key (saved anyway)."
    fi
    read -rp "Remote PROJECT ROOT [$cr]: " dest; dest=$(echo "${dest:-$cr}" | tr -d ',' | xargs)
    read -rp "Transport registry|bundle [$ct]: " transport
    transport=$(echo "$transport" | tr -d ', ' | tr '[:upper:]' '[:lower:]'); transport="${transport:-$ct}"
    [[ "$transport" == "bundle" ]] || transport="registry"

    local new="$name,$host,$user,$port,$key,$dest,$transport"
    if [[ "$new" == "$old" ]]; then info "No changes."; return; fi
    server_verify_root "$new" || true       # informational; path may be set up later
    confirm "Save changes to '$name' (transport: $transport)?" || { info "Aborted."; return; }
    cp "$SERVERS_FILE" "$SERVERS_FILE.bak.$(date +%Y%m%d_%H%M%S)" 2>/dev/null
    local tmp; tmp=$(mktemp)
    while IFS= read -r l; do [[ "$l" == "$old" ]] && echo "$new" || echo "$l"; done < "$SERVERS_FILE" > "$tmp"
    mv "$tmp" "$SERVERS_FILE"
    success "Updated '$name'. Re-run Release/Env for this tier to apply the new settings."
    audit "SERVER-EDIT" "name=$name host=$host root=$dest transport=$transport"
}

# Non-interactive scp of one local file/dir to a KNOWN server (no pick_servers).
# $1=csv $2=localpath $3=artifact-type. Creates the routed remote dir. Returns scp rc.
transfer_send_to() {
    parse_server "$1"
    local rdir; rdir=$(remote_path_for "$3" "$S_ROOT")
    local sopts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)
    [[ -n "$S_KEY" ]]  && sopts+=(-i "$S_KEY")
    [[ -n "$S_PORT" ]] && sopts+=(-P "$S_PORT")     # scp uses -P
    [[ -d "$2" ]] && sopts+=(-r)
    remote_exec "$1" "mkdir -p '$rdir'" >/dev/null 2>&1
    scp "${sopts[@]}" "$2" "${S_USER}@${S_HOST}:${rdir}/"
}

# From a tier's compose FILE, print the concrete image refs it will run at $ver,
# resolving ${REGISTRY_URL} and ${TAG}/${TAG:-default}. This is what a bundle for
# that tier MUST contain (same names, or the tier's `up` won't find the images).
_resolve_tier_images() {   # $1=compose_file  $2=ver
    local reg="${REGISTRY_URL:-}" ver="$2"
    grep -E '^[[:space:]]*image:' "$1" \
      | sed -E 's/^[[:space:]]*image:[[:space:]]*//; s/^["'\'']//; s/["'\'']$//' \
      | sed -e "s#\${REGISTRY_URL}#${reg}#g" -e "s#\$REGISTRY_URL#${reg}#g" \
            -e "s#\${TAG:-[^}]*}#${ver}#g" -e "s#\${TAG}#${ver}#g" -e "s#\$TAG#${ver}#g" \
      | sed '/^$/d' | sort -u
}

# Sanity + auto-pick: fetch a tier's compose, resolve the image refs it needs at
# $ver, and show which are PRESENT locally on UAT (shippable in a bundle) vs
# MISSING. Populates global TIER_PRESENT_REFS with the shippable refs. Because the
# refs come from the tier's OWN compose, a bundle built from them can't have the
# name-mismatch footgun. Returns 1 if the tier compose can't be read.
tier_image_plan() {   # $1=csv  $2=ver
    parse_server "$1"
    local tc; tc=$(mktemp)
    remote_capture "$1" "cat '$S_ROOT/docker-compose.yml'" > "$tc"
    if [[ ! -s "$tc" ]]; then error "Cannot read $S_ROOT/docker-compose.yml on $S_NAME."; rm -f "$tc"; return 1; fi
    local refs=() r; while IFS= read -r r; do [[ -n "$r" ]] && refs+=("$r"); done < <(_resolve_tier_images "$tc" "$2")
    rm -f "$tc"
    TIER_PRESENT_REFS=()
    [[ ${#refs[@]} -eq 0 ]] && { warn "  No image: refs found in $S_NAME compose."; return 0; }
    echo "  IMAGE PLAN — $S_NAME (tag: $2)"
    printf "  %-46s %s\n" "IMAGE REF (as the tier will run it)" "LOCAL"
    local missing=0
    for r in "${refs[@]}"; do
        if docker image inspect "$r" >/dev/null 2>&1; then
            printf "  %-46s %b\n" "$r" "${C_GREEN}present${C_RESET}"; TIER_PRESENT_REFS+=("$r")
        else
            printf "  %-46s %b\n" "$r" "${C_RED}MISSING${C_RESET}"; missing=$((missing + 1))
        fi
    done
    [[ $missing -gt 0 ]] && warn "  $missing image(s) not present locally on UAT — build/pull/retag them here first (they can't be bundled)."
    return 0
}

# Build a bundle tar.gz from an explicit list of image refs (quiet; prints the
# bundle path on stdout). Used to auto-assemble exactly what a bundle tier needs.
_bundle_from_refs() {   # $@ = refs
    local ts base dir out r n=0
    ts=$(date +%Y%m%d_%H%M%S); base="${ENVIRONMENT}_tierbundle_${ts}"
    dir="$BUNDLE_DIR/$base"; mkdir -p "$dir"; : > "$dir/manifest.tsv"
    for r in "$@"; do
        local f="$dir/${r//[:\/]/_}.tar.gz"
        if ( docker save "$r" | gzip > "$f" ) 2>/dev/null; then printf '%s\t%s\n' "$r" "$r" >> "$dir/manifest.tsv"; n=$((n + 1)); fi
    done
    [[ $n -eq 0 ]] && { rm -rf "$dir"; return 1; }
    out="${dir}_${n}img.tar.gz"; ( tar -czf "$out" -C "$BUNDLE_DIR" "$base" ) 2>/dev/null; rm -rf "$dir"
    echo "$out"
}

# Standalone preflight: show the image plan for selected tier(s) at a tag.
orch_image_plan() {
    require_project
    local servers; servers=$(pick_servers) || return 1
    local ver; read -rp "Tag to check [latest]: " ver; ver="${ver:-latest}"
    local csv
    while IFS= read -r csv; do
        [[ -z "$csv" ]] && continue
        parse_server "$csv"
        echo ""; info "== $S_NAME (transport: $S_TRANSPORT) =="
        tier_image_plan "$csv" "$ver"
    done <<< "$servers"
}

# Release to selected tier(s), transport-aware. registry: remote `docker compose
# pull`; bundle: AUTO-build a bundle of exactly the images the tier's compose needs
# (see tier_image_plan) + ship + remote `docker load`. Both then run the
# update_stack sequence REMOTELY (pull/load -> migrate-if-flyway -> force-recreate)
# with `set -e` so a bad migration aborts before containers are recreated.
# Release one tier. $1=server csv, $2=version tag, $3=assume_yes (skip the
# per-tier Proceed confirm when releasing all). Returns: 0 ok · 1 failed · 2 skipped.
_release_one_tier() {
    local csv="$1" ver="$2" assume="${3:-}"
    parse_server "$csv"
    echo ""; logboth "════ Release to $S_NAME ($S_HOST) — transport: $S_TRANSPORT, tag: $ver ════"
    if [[ "$assume" != "yes" ]]; then
        confirm "  Proceed with $S_NAME?" || { logboth "  [$(date '+%H:%M:%S')] $S_NAME: skipped by user."; return 2; }
    fi

    # --- Stage image onto the tier ---
    if [[ "$S_TRANSPORT" == "bundle" ]]; then
        logboth "  [$(date '+%H:%M:%S')] $S_NAME ▶ resolving images needed (tag $ver)..."
        tier_image_plan "$csv" "$ver" || { error "  $S_NAME: cannot read tier compose."; return 1; }
        if [[ ${#TIER_PRESENT_REFS[@]} -eq 0 ]]; then
            error "  $S_NAME: no shippable images present locally on UAT — build/pull them here, then retry."; return 1
        fi
        if [[ "$assume" != "yes" ]]; then
            confirm "  Build a bundle of the ${#TIER_PRESENT_REFS[@]} present image(s) and ship to $S_NAME?" || { logboth "  $S_NAME: skipped."; return 2; }
        fi
        local bf; bf=$(_bundle_from_refs "${TIER_PRESENT_REFS[@]}") || { error "  $S_NAME: bundle build failed."; return 1; }
        logboth "  [$(date '+%H:%M:%S')] $S_NAME ▶ shipping $(basename "$bf") (SFTP)..."
        transfer_send_to "$csv" "$bf" bundle || { error "  $S_NAME: transfer failed."; return 1; }
        logboth "  [$(date '+%H:%M:%S')] $S_NAME ▶ loading bundle on the tier (docker load)..."
        remote_exec "$csv" "cd '$S_ROOT' && b=\$(ls -t .deploy-data/images/bundles/*.tar.gz 2>/dev/null | head -n1); [ -z \"\$b\" ] && { echo 'no bundle found on tier'; exit 1; }; tmp=\$(mktemp -d); tar -xzf \"\$b\" -C \"\$tmp\"; find \"\$tmp\" -name '*.tar.gz' -exec sh -c 'gunzip -c \"\$1\" | docker load' _ {} \\; ; rm -rf \"\$tmp\"; rm -f \"\$b\"" \
            || { error "  $S_NAME: remote load failed."; return 1; }
        rm -f "$bf"      # auto-created transfer bundle no longer needed (loaded on the tier)
        logboth "  [$(date '+%H:%M:%S')] $S_NAME ▶ cleaned up transfer bundle (local + tier)."
    fi

    # Common prefix for each remote phase (cd + env for ${REGISTRY_URL}/${TAG})
    local pref="cd '$S_ROOT' && export REGISTRY_URL='${REGISTRY_URL:-}' TAG='$ver';"

    # --- Phase 1: pull (registry tiers only; non-fatal) ---
    if [[ "$S_TRANSPORT" == "registry" ]]; then
        logboth "  [$(date '+%H:%M:%S')] $S_NAME ▶ pulling images from registry (can take a few min — live output below)..."
        remote_exec "$csv" "$pref docker compose --env-file .env pull" \
            || logboth "  [$(date '+%H:%M:%S')] $S_NAME   pull failed/unreachable — continuing with local images."
    fi

    # --- Phase 2: migrate (fail-fast; skips recreate on a bad migration) ---
    logboth "  [$(date '+%H:%M:%S')] $S_NAME ▶ running migrations (flyway if present)..."
    if ! remote_exec "$csv" "$pref if docker compose --env-file .env config --services | grep -qx flyway; then docker compose --env-file .env run --rm flyway migrate; else echo '(no flyway service — nothing to migrate)'; fi"; then
        error "  [$S_NAME] migration FAILED — NOT recreating containers."
        audit "ORCH-RELEASE" "tier=$S_NAME transport=$S_TRANSPORT tag=$ver result=migrate-fail"
        return 1
    fi

    # --- Phase 3: recreate ---
    logboth "  [$(date '+%H:%M:%S')] $S_NAME ▶ recreating containers (up -d --force-recreate)..."
    if remote_exec "$csv" "$pref docker compose --env-file .env up -d --force-recreate --remove-orphans"; then
        logboth "  [$(date '+%H:%M:%S')] $S_NAME ✓ released (tag: $ver)."
        record_deployed_version "$ver" "release->$S_NAME($S_TRANSPORT)"
        audit "ORCH-RELEASE" "tier=$S_NAME transport=$S_TRANSPORT tag=$ver result=ok"
        return 0
    fi
    error "  [$S_NAME] recreate FAILED (see remote output above)."
    audit "ORCH-RELEASE" "tier=$S_NAME transport=$S_TRANSPORT tag=$ver result=up-fail"
    return 1
}

orch_release() {
    require_project
    [[ -z "${REGISTRY_URL:-}" ]] && warn "REGISTRY_URL not set — registry-transport tiers can't resolve \${REGISTRY_URL}/... images."
    local servers; servers=$(pick_servers) || return 1
    get_version_for_deploy || return 1
    local ver="$VERSION" csv
    # ONE confirmation up front — you picked the tiers + tag, so don't re-ask per tier.
    echo ""; echo "Release plan (tag: $ver):"
    while IFS= read -r csv; do [[ -z "$csv" ]] && continue; parse_server "$csv"; printf "  - %-16s %s\n" "$S_NAME" "$S_TRANSPORT"; done <<< "$servers"
    confirm "Proceed with release to the above tier(s)?" || { info "Aborted."; return; }
    open_run_log "release"
    while IFS= read -r csv; do
        [[ -z "$csv" ]] && continue
        _release_one_tier "$csv" "$ver" yes      # assume-yes: no per-tier prompts
    done <<< "$servers"
    echo ""; logboth "Release run complete. Full log: $RUN_LOG"
    RUN_LOG=""
}

# Release to ALL saved tiers in dependency order: db -> client -> admin -> others.
# Stops if the DB tier fails (app tiers depend on it); for later tiers, asks
# whether to keep going so one failing app tier doesn't silently block the rest.
orch_release_all() {
    require_project
    [[ -z "${REGISTRY_URL:-}" ]] && warn "REGISTRY_URL not set — registry-transport tiers can't resolve \${REGISTRY_URL}/... images."
    servers_ensure_file
    local lines=() l
    while IFS= read -r l; do [[ -n "$l" && "$l" != \#* ]] && lines+=("$l"); done < <(grep -vE '^\s*(#|$)' "$SERVERS_FILE")
    [[ ${#lines[@]} -eq 0 ]] && { error "No tiers saved (Manage Tiers first)."; return 1; }

    # Order by role matched in the tier NAME: db first, then client, then admin,
    # then anything else (in file order).
    local ordered=() used="," i name role
    for role in db client admin; do
        for i in "${!lines[@]}"; do
            [[ ",$used," == *",$i,"* ]] && continue
            name="${lines[$i]%%,*}"
            printf '%s' "$name" | grep -qi "$role" && { ordered+=("${lines[$i]}"); used="$used$i,"; }
        done
    done
    for i in "${!lines[@]}"; do [[ ",$used," == *",$i,"* ]] || ordered+=("${lines[$i]}"); done

    echo "Release order (db → client → admin):"
    local n=1; for l in "${ordered[@]}"; do parse_server "$l"; printf "  %d. %-16s %s\n" "$n" "$S_NAME" "$S_TRANSPORT"; n=$((n + 1)); done
    confirm "Release to ALL ${#ordered[@]} tier(s) in this order (tag chosen next)?" || { info "Aborted."; return; }
    get_version_for_deploy || return 1
    local ver="$VERSION" csv rc first=1
    open_run_log "release-all"
    for csv in "${ordered[@]}"; do
        parse_server "$csv"
        local is_db=0; printf '%s' "$S_NAME" | grep -qi db && is_db=1
        _release_one_tier "$csv" "$ver" yes; rc=$?
        if [[ $rc -eq 1 ]]; then
            if [[ $is_db -eq 1 ]]; then
                error "DB tier failed — aborting the run (client/admin depend on it)."
                logboth "Release-all ABORTED after DB failure. Full log: $RUN_LOG"; RUN_LOG=""; return 1
            fi
            confirm "  $S_NAME failed — continue with the remaining tier(s)?" || { logboth "Release-all stopped by user. Full log: $RUN_LOG"; RUN_LOG=""; return 1; }
        fi
        first=0
    done
    echo ""; logboth "Release-all complete. Full log: $RUN_LOG"
    RUN_LOG=""
}

# Read-only: docker compose ps on selected tier(s).
orch_remote_status() {
    local servers; servers=$(pick_servers) || return 1
    local csv
    while IFS= read -r csv; do
        [[ -z "$csv" ]] && continue
        parse_server "$csv"
        echo ""; info "== $S_NAME ($S_HOST) =="
        remote_exec "$csv" "cd '$S_ROOT' && docker compose ps" || warn "  (unreachable or compose error)"
    done <<< "$servers"
}

# Read-only: tail logs from ONE tier (optionally one service).
orch_remote_logs() {
    local servers; servers=$(pick_servers) || return 1
    local csv; csv=$(echo "$servers" | head -n1)
    parse_server "$csv"
    local svc; read -rp "Service (blank = all): " svc; svc=$(echo "$svc" | xargs)
    local n; read -rp "Lines to tail [200]: " n; n=$(echo "$n" | tr -cd '0-9'); n="${n:-200}"
    info "Last $n lines from $S_NAME ${svc:+($svc)} ..."
    remote_exec "$csv" "cd '$S_ROOT' && docker compose logs --tail $n $svc"
}

# Connectivity + readiness check for selected tier(s): SSH reachable, project
# root present, compose/.env there, docker available.
orch_tier_check() {
    local servers; servers=$(pick_servers) || return 1
    local csv
    while IFS= read -r csv; do
        [[ -z "$csv" ]] && continue
        parse_server "$csv"
        echo ""; info "== $S_NAME ($S_USER@$S_HOST:$S_PORT · transport: $S_TRANSPORT) =="
        remote_exec "$csv" "if cd '$S_ROOT' 2>/dev/null; then echo 'root OK: $S_ROOT'; ls -1 docker-compose.yml .env 2>/dev/null || echo 'WARN: docker-compose.yml/.env missing in root'; docker --version 2>/dev/null || echo 'WARN: docker not found'; else echo 'FAIL: cannot cd to $S_ROOT'; fi" \
            || warn "  SSH failed for $S_NAME (host/port/key/firewall)."
    done <<< "$servers"
}

# Multi-select over saved servers; prints chosen CSV lines (menu -> stderr).
pick_servers() {
    servers_ensure_file
    local all=() l
    while IFS= read -r l; do [[ -n "$l" && "$l" != \#* ]] && all+=("$l"); done < <(grep -vE '^\s*(#|$)' "$SERVERS_FILE")
    [[ ${#all[@]} -eq 0 ]] && { error "No servers saved — add one first (Manage Servers)." >&2; return 1; }
    echo "Select server(s) — e.g. '1 3', '2-4', or 'all':" >&2
    local i=1; for l in "${all[@]}"; do echo "  $i. ${l%%,*}  ($(echo "$l" | cut -d, -f3)@$(echo "$l" | cut -d, -f2))" >&2; i=$((i+1)); done
    local input; read -rp "Selection: " input
    [[ -z "$input" ]] && { error "Nothing selected." >&2; return 1; }
    local out=() tok j
    if [[ "$input" =~ ^[Aa]([Ll][Ll])?$ ]]; then printf '%s\n' "${all[@]}"; return; fi
    for tok in ${input//,/ }; do
        if [[ "$tok" =~ ^[0-9]+-[0-9]+$ ]]; then
            for ((j=${tok%-*}; j<=${tok#*-}; j++)); do (( j>=1 && j<=${#all[@]} )) && out+=("${all[$((j-1))]}"); done
        elif [[ "$tok" =~ ^[0-9]+$ ]]; then
            (( tok>=1 && tok<=${#all[@]} )) && out+=("${all[$((tok-1))]}")
        fi
    done
    [[ ${#out[@]} -eq 0 ]] && { error "No valid selection." >&2; return 1; }
    printf '%s\n' "${out[@]}"
}

# Send a local file/dir to one or more saved servers via scp. The 2nd arg is the
# artifact type (bundle|single|backup|file); it decides the remote subfolder
# UNDER each server's project root (see remote_path_for) so the file lands where
# the far side's Import/Restore menus already look. Targets are shown + confirmed
# before anything is sent, and the remote folder is created if missing.
transfer_send() {
    local local_path="$1" atype="${2:-file}"
    [[ -e "$local_path" ]] || { error "Local path not found: $local_path"; return 1; }
    local servers; servers=$(pick_servers) || return 1

    local name host user port key root rdir ok=0 fail=0
    echo ""; echo "Planned transfers — $(basename "$local_path")  (type: $atype):"
    while IFS=',' read -r name host user port key root; do
        [[ -z "$name" ]] && continue
        rdir=$(remote_path_for "$atype" "$root")
        printf "  %-16s -> %s\n" "$name" "${user}@${host}:${rdir}/"
    done <<< "$servers"
    echo ""
    confirm "Proceed with these transfers?" || { info "Aborted."; return; }

    while IFS=',' read -r name host user port key root; do
        [[ -z "$name" ]] && continue
        rdir=$(remote_path_for "$atype" "$root")
        local sshopts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)
        local scpopts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)
        [[ -n "$key" ]]  && { sshopts+=(-i "$key");  scpopts+=(-i "$key"); }
        [[ -n "$port" ]] && { sshopts+=(-p "$port"); scpopts+=(-P "$port"); }   # ssh:-p  scp:-P
        [[ -d "$local_path" ]] && scpopts+=(-r)
        info "-> $name ($user@$host:${rdir}/) $([[ -z "$key" ]] && echo '(password prompt x2: mkdir + copy)')"
        # scp won't create parent dirs — ensure the routed folder exists first.
        ssh "${sshopts[@]}" "${user}@${host}" "mkdir -p '$rdir'" 2>/dev/null
        if scp "${scpopts[@]}" "$local_path" "${user}@${host}:${rdir}/"; then
            success "   sent to $name:$rdir"; ok=$((ok+1)); audit "SFTP-SEND" "file=$(basename "$local_path") type=$atype -> $name($host):$rdir result=ok"
        else
            error "   FAILED to $name"; fail=$((fail+1)); audit "SFTP-SEND" "file=$(basename "$local_path") type=$atype -> $name($host):$rdir result=fail"
        fi
    done <<< "$servers"
    echo ""; info "Sent OK: $ok   Failed: $fail"
}

# Pull a remote file/dir from ONE server to a local folder.
transfer_pull() {
    local servers; servers=$(pick_servers) || return 1
    servers=$(echo "$servers" | head -n1)   # pull is single-source
    local name host user port key root
    IFS=',' read -r name host user port key root <<< "$servers"
    root="${root%/}"
    info "Known remote locations under this server's project root ($root):"
    info "  backups : $root/.deploy-data/backups"
    info "  bundles : $root/.deploy-data/images/bundles"
    info "  cron DB backups (db server only): ${root}_backups"
    read -rp "Remote path to pull (absolute, or relative to $root): " rpath; rpath=$(echo "$rpath" | xargs)
    [[ -z "$rpath" ]] && { error "Remote path required."; return 1; }
    [[ "$rpath" != /* ]] && rpath="${root}/$rpath"
    read -rp "Local destination folder [.]: " ldir; ldir="${ldir:-.}"
    mkdir -p "$ldir" 2>/dev/null
    local opts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -r)
    [[ -n "$key" ]] && opts+=(-i "$key")
    [[ -n "$port" ]] && opts+=(-P "$port")
    info "Pulling $name:$rpath -> $ldir $([[ -z "$key" ]] && echo '(password prompt)')"
    if scp "${opts[@]}" "${user}@${host}:${rpath}" "$ldir/"; then
        success "Pulled into $ldir"; audit "SFTP-PULL" "$name($host):$rpath -> $ldir result=ok"
    else
        error "Pull failed."; audit "SFTP-PULL" "$name($host):$rpath -> $ldir result=fail"
    fi
}

sftp_test_server() {
    local servers; servers=$(pick_servers) || return 1
    servers=$(echo "$servers" | head -n1)
    local name host user port key dest
    IFS=',' read -r name host user port key dest <<< "$servers"
    local opts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode="$([[ -n "$key" ]] && echo yes || echo no)")
    [[ -n "$key" ]] && opts+=(-i "$key")
    [[ -n "$port" ]] && opts+=(-p "$port")
    info "Testing $user@$host:$port ..."
    if ssh "${opts[@]}" "${user}@${host}" 'echo REACHABLE; uname -a; echo "remote dir:"; ls -ld "'"$dest"'" 2>/dev/null || true'; then
        success "$name reachable + authenticated."
    else
        error "$name unreachable or auth failed (check host/port/key/firewall)."
    fi
}

menu_servers() {
    while true; do
        banner
        echo "MANAGE SERVERS ($SERVERS_FILE)"
        echo "--------------------------------------------------------"
        echo "Saved SSH targets for transfers. Only the .pem key PATH is stored;"
        echo "passwords are never saved (asked each time when no key is set)."
        echo "--------------------------------------------------------"
        echo "1. Add Server (guided)      verifies docker-compose.yml on the host"
        echo "2. List Servers"
        echo "3. Edit Server              change path / transport / host (re-verifies)"
        echo "4. Remove Server"
        echo "0. Back"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) servers_add ;;
            2) servers_list ;;
            3) servers_edit ;;
            4) servers_remove ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

menu_transfer() {
    while true; do
        banner
        echo "REMOTE TRANSFER (SFTP/SCP)"
        echo "--------------------------------------------------------"
        echo "Move bundles/backups/files between hosts over SSH — same server list as"
        echo "Release Orchestration. Uses a server's .pem key when set, else asks the"
        echo "password. Bundles/backups auto-land in the remote <root>/.deploy-data/..."
        echo "--------------------------------------------------------"
        echo " SEND  (this host -> server)"
        echo "1. Send a Bundle              image bundle -> remote .deploy-data/images/bundles"
        echo "2. Send a Backup              DB / MinIO / full backup -> remote .deploy-data/backups"
        echo "3. Sync Config/Cert Folders   certs/config/vendor -> <root>/<same path> (structured)"
        echo "4. Send Any File              ONE-OFF file -> tier project root (flattened; not for trees)"
        echo " RECEIVE  (server -> this host)"
        echo "5. Pull a File                from one server to a local folder"
        echo " SERVERS"
        echo "6. Manage Servers             add / list / edit / remove (guided)"
        echo "7. Test Connection            ssh reachability + auth"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) local b; b=$(pick_bundle) && transfer_send "$b" bundle ;;
            2) local f; f=$(pick_backup_file '*.sql.gz minio_*/ backup_*.zip backup_*.tar.gz' 'backup') && transfer_send "$f" backup ;;
            3) orch_sync_files ;;   # same structured folder-sync used by Release Orchestration
            4) local p; read -rp "Local file path to send: " p; p=$(echo "$p" | xargs)
               command -v cygpath >/dev/null 2>&1 && p=$(cygpath -u "$p" 2>/dev/null || echo "$p")
               [[ -n "$p" ]] && transfer_send "$p" file || info "Cancelled." ;;
            5) transfer_pull ;;
            6) menu_servers ;;
            7) sftp_test_server ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

# Dump a compose file as "svc<TAB>env|vol<TAB>item" lines (env KEYS + volume
# mounts per service). Heuristic text parse of the known 2/4/6-space layout.
_compose_dump() {
    awk '
      /^  [A-Za-z0-9_.-]+:[ \t]*$/ { cur=$1; sub(/:.*/,"",cur); sect=""; next }
      /^[A-Za-z]/                  { cur=""; sect="" }
      cur=="" { next }
      /^    environment:[ \t]*$/ { sect="env"; next }
      /^    volumes:[ \t]*$/     { sect="vol"; next }
      /^    [A-Za-z]/            { sect="" }
      sect=="env" && /^      [A-Za-z_][A-Za-z0-9_]*:/ { k=$1; sub(/:.*/,"",k); print cur"\tenv\t"k; next }
      sect=="env" && /^      - /                      { k=$2; sub(/=.*/,"",k); print cur"\tenv\t"k; next }
      sect=="vol" && /^      - /                      { l=$0; sub(/^      - /,"",l); sub(/[ \t]+$/,"",l); print cur"\tvol\t"l; next }
    ' "$1"
}

# Dry-run: for the services a tier runs, show env keys + volume mounts that exist
# in the UAT master compose but are MISSING in the tier's compose (and vice versa).
orch_compose_drift() {
    require_project
    local servers; servers=$(pick_servers) || return 1
    local csv
    while IFS= read -r csv; do
        [[ -z "$csv" ]] && continue
        parse_server "$csv"
        echo ""; info "== Compose drift: UAT vs $S_NAME =="
        local tf; tf=$(mktemp)
        remote_capture "$csv" "cat '$S_ROOT/docker-compose.yml'" > "$tf"
        [[ -s "$tf" ]] || { error "  Cannot read $S_ROOT/docker-compose.yml on $S_NAME."; rm -f "$tf"; continue; }
        local tsvcs; tsvcs=$(grep -E '^  [A-Za-z0-9_.-]+:[[:space:]]*$' "$tf" | sed 's/[: ]//g' | sort -u)
        [[ -z "$tsvcs" ]] && { warn "  No services parsed from tier compose."; rm -f "$tf"; continue; }
        local pat; pat=$(echo "$tsvcs" | paste -sd'|' -)
        local ud td; ud=$(mktemp); td=$(mktemp)
        _compose_dump "$COMPOSE_FILE" | grep -E "^($pat)$(printf '\t')" | sort -u > "$ud"
        _compose_dump "$tf" | sort -u > "$td"
        echo "  Services compared: $(echo "$tsvcs" | tr '\n' ' ')"
        echo "  --- in UAT, MISSING in $S_NAME (svc / kind / item) ---"
        comm -23 "$ud" "$td" | sed 's/\t/  /g; s/^/    - /' | _or_none
        echo "  --- in $S_NAME, not in UAT (informational) ---"
        comm -13 "$ud" "$td" | sed 's/\t/  /g; s/^/    + /' | _or_none
        rm -f "$tf" "$ud" "$td"
    done <<< "$servers"
    echo ""
    info "Heuristic compare (env keys + volume mounts). For .env VALUES use Propagate Env."
    info "Compose STRUCTURE isn't auto-merged — edit the tier compose (Manage Tiers shows its path) or scp an updated file."
}

# scp a local file/dir to an explicit remote directory (preserving the item),
# creating the parent on the far side first. $1=csv $2=localpath $3=remote_parent_dir
_scp_to() {
    parse_server "$1"
    local o=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -r)
    [[ -n "$S_KEY" ]]  && o+=(-i "$S_KEY")
    [[ -n "$S_PORT" ]] && o+=(-P "$S_PORT")
    remote_exec "$1" "mkdir -p '$3'" >/dev/null 2>&1
    scp "${o[@]}" "$2" "${S_USER}@${S_HOST}:$3/"
}

# Sync the compose's BIND-MOUNT host folders (the ./... paths — certs, vendor
# JARs, nginx templates, postgres configs, etc.) from UAT to a tier. These live on
# disk next to the compose and are easy to forget on a new tier. Shows a table
# (present on UAT / present on tier), then copies the ones MISSING on the tier.
orch_sync_files() {
    require_project
    local servers; servers=$(pick_servers) || return 1
    local csv
    while IFS= read -r csv; do
        [[ -z "$csv" ]] && continue
        parse_server "$csv"
        echo ""; info "== Bind-mount folders: UAT vs $S_NAME =="
        # Prefer the TIER's own compose for the list of mounts it needs; fall back
        # to UAT's compose if the tier's isn't readable.
        local tf; tf=$(mktemp); remote_capture "$csv" "cat '$S_ROOT/docker-compose.yml'" > "$tf"
        local srcfile="$COMPOSE_FILE"
        [[ -s "$tf" ]] && srcfile="$tf" || warn "  Tier compose unreadable — using UAT compose for the mount list."
        local srcs=() s
        while IFS= read -r s; do [[ -n "$s" ]] && srcs+=("$s"); done \
            < <(grep -oE '^[[:space:]]*-[[:space:]]+\./[^:]+:' "$srcfile" | sed -E 's/^[[:space:]]*-[[:space:]]+//; s/:$//' | sort -u)
        rm -f "$tf"
        [[ ${#srcs[@]} -eq 0 ]] && { info "  No relative bind-mount folders (./...) referenced."; continue; }

        local to_copy=() present_both=() all_local=() rel lstat rstat
        printf "  %-42s %-7s %-7s\n" "PATH (relative to project root)" "ON UAT" "ON TIER"
        echo "  --------------------------------------------------------------"
        for s in "${srcs[@]}"; do
            rel="${s#./}"
            [[ -e "$PROJECT_DIR/$rel" ]] && lstat="yes" || lstat="NO"
            remote_exec "$csv" "test -e '$S_ROOT/$rel'" >/dev/null 2>&1 && rstat="yes" || rstat="NO"
            printf "  %-42s %-7s %-7s\n" "$rel" "$lstat" "$rstat"
            [[ "$lstat" == "yes" ]] && all_local+=("$rel")
            [[ "$lstat" == "yes" && "$rstat" == "NO"  ]] && to_copy+=("$rel")
            [[ "$lstat" == "yes" && "$rstat" == "yes" ]] && present_both+=("$rel")
        done
        echo "  → ${#to_copy[@]} missing on $S_NAME, ${#present_both[@]} already present."
        [[ ${#all_local[@]} -eq 0 ]] && { warn "  Nothing on UAT to copy."; continue; }

        # Explicit choice — never silently overwrite existing tier files.
        local targets=()
        echo "  What should I copy to $S_NAME?"
        echo "    1. MISSING only (${#to_copy[@]}) — recommended, won't touch existing files"
        echo "    2. FORCE re-copy ALL (${#all_local[@]}) — OVERWRITES the ${#present_both[@]} existing folder(s) (updates changed certs/configs)"
        echo "    0. Skip this tier"
        local ch; read -rp "  Choose [1/2/0]: " ch </dev/tty
        case "$ch" in
            1) targets=("${to_copy[@]}") ;;
            2) confirm "  FORCE will OVERWRITE ${#present_both[@]} existing folder(s) on $S_NAME (certs/configs). Sure?" \
                   && targets=("${all_local[@]}") || { info "  Skipped $S_NAME."; continue; } ;;
            *) info "  Skipped $S_NAME (dry-run only)."; continue ;;
        esac
        [[ ${#targets[@]} -eq 0 ]] && { success "  Nothing to copy for $S_NAME."; continue; }

        open_run_log "sync-files"
        local ok=0 parent
        for rel in "${targets[@]}"; do
            parent=$(dirname "$S_ROOT/$rel")
            logboth "  [$(date '+%H:%M:%S')] $S_NAME ▶ copying $rel ..."
            if _scp_to "$csv" "$PROJECT_DIR/$rel" "$parent"; then ok=$((ok + 1)); else error "    failed: $rel"; fi
        done
        logboth "  [$(date '+%H:%M:%S')] $S_NAME: copied $ok/${#targets[@]} folder(s)$([[ "$ch" == 2 ]] && echo ' (force)')."
        audit "SYNC-FILES" "tier=$S_NAME copied=$ok/${#targets[@]} mode=$([[ "$ch" == 2 ]] && echo force || echo missing-only)"
        RUN_LOG=""
    done <<< "$servers"
    echo ""
    info "Option 1 copies MISSING only (safe); option 2 FORCE-overwrites existing folders (updated certs/configs)."
    info "Absolute host paths (e.g. /etc/localtime) and named volumes are ignored — only ./... folders."
}

# --- Release Orchestration (UAT control node -> prod tiers) ---
menu_orchestrate() {
    while true; do
        banner
        echo "RELEASE ORCHESTRATION — control node -> prod tiers"
        echo "--------------------------------------------------------"
        echo "From UAT: sync env + release (ship/pull -> migrate -> deploy) to the"
        echo "tiers over SSH. Per-tier transport (registry|bundle) is set in Manage"
        echo "Tiers. Start/stop stays LOCAL on each tier machine. Registry-transport"
        echo "tiers must already be 'docker login'ed to the registry."
        echo "--------------------------------------------------------"
        echo " TIERS"
        echo "1. Manage Tiers                 add / list / remove (servers + transport)"
        echo "2. Tier Readiness Check         ssh · project root · compose/.env · docker"
        echo " ENV & COMPOSE"
        echo "3. Env Diff vs Tier(s)          dry-run: .env value diff (needed keys)"
        echo "4. Propagate Env to Tier(s)     push needed keys (preview + confirm, backup)"
        echo "5. Compose Drift vs Tier(s)     dry-run: env keys + volumes in UAT not in tier"
        echo " RELEASE"
        echo "6. Tier Image Plan (preflight)  what would ship + local presence (bundle)"
        echo "7. Release to Tier(s)           pick one/some"
        echo "8. Release to ALL               ordered: db → client → admin"
        echo " DATA"
        echo "9. Sync Config/Cert Folders     copy bind-mount ./folders you might miss (UAT → tier)"
        echo " OBSERVE  (read-only)"
        echo "10. Remote Status               docker compose ps"
        echo "11. Remote Logs (tail)          last N lines from a tier"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) menu_servers ;;
            2) orch_tier_check ;;
            3) orch_env_sync dryrun ;;
            4) orch_env_sync apply ;;
            5) orch_compose_drift ;;
            6) orch_image_plan ;;
            7) orch_release ;;
            8) orch_release_all ;;
            9) orch_sync_files ;;
            10) orch_remote_status ;;
            11) orch_remote_logs ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}

require_docker || warn "Continuing, but Docker actions will fail until the daemon is up."
if [[ ! -f "$CREDENTIALS_FILE" ]]; then
    first_run_wizard        # first launch: guided setup (persists config, so runs once)
else
    discover_compose_file   # returning user: just re-select the saved project
fi

menu_row() { printf "  %2s. %-24s %s\n" "$1" "$2" "$3"; }

# Compact one-line status for the MAIN MENU only (not banner() — keeps submenus
# fast). Instant, always-safe bits first (last tag from the history file); the
# docker bits run only when the daemon answers and are timeout-guarded so a
# down/slow daemon can never hang the menu.
main_status_line() {
    local last_tag="-" hist
    hist=$(version_history_file 2>/dev/null)
    [[ -f "$hist" ]] && last_tag=$(awk -F'\t' -v e="$ENVIRONMENT" '$2==e{t=$3} END{print (t==""?"-":t)}' "$hist")

    if [[ -z "$COMPOSE_FILE" ]]; then
        printf 'status: <no project> · last tag: %s\n' "$last_tag"
    elif docker info >/dev/null 2>&1; then
        # Call `docker compose` DIRECTLY (not the dc()/get_services() shell
        # functions) — `timeout` only guards external commands, not functions.
        local running total
        running=$(timeout 6 docker compose -f "$COMPOSE_FILE" --project-directory "$PROJECT_DIR" ps --services 2>/dev/null | grep -c .)
        total=$(timeout 6 docker compose -f "$COMPOSE_FILE" --project-directory "$PROJECT_DIR" config --services 2>/dev/null | grep -c .)
        printf 'status: %s/%s up · last tag: %s\n' "${running:-0}" "${total:-0}" "$last_tag"
    else
        printf 'status: docker down · last tag: %s\n' "$last_tag"
    fi
}


# --- Main menu ---
# Menu taxonomy — keep new actions in the right domain and update all three
# spots together (label row, case dispatch, and any "(N)" help references):
#   SERVICE OPERATIONS  1 menu_service · 2 menu_status · 3 menu_toolbox · 4 menu_flyway
#   BUILD & SHIP        5 menu_build · 6 menu_registry · 7 menu_release
#   DATA & STORAGE      8 menu_backup · 9 menu_images · 10 menu_volumes · 11 menu_transfer
#   SYSTEM & UTILITY    12 menu_setup · 13 menu_env · 14 menu_system
#   ORCHESTRATION       15 menu_orchestrate  (UAT control node -> prod tiers)
# Placement rule of thumb: acts on THIS project's containers -> Service Ops;
# produces/ships images -> Build & Ship; persistent data/artifacts -> Data;
# tool/host/diagnostics -> System & Utility.
while true; do
    banner
    main_status_line
    echo "MAIN MENU"
    echo "========================================================"
    echo " SERVICE OPERATIONS"
    menu_row 1  "Service Lifecycle"     "deploy · update · restart · stop"
    menu_row 2  "Status & Logs"         "overview · health · logs · inspect"
    menu_row 3  "Service Toolbox"       "shell · exec · Postgres · MinIO · nginx"
    menu_row 4  "Database Migrations"   "Flyway: migrate · info · validate · repair"
    echo " BUILD & SHIP  (open network)"
    menu_row 5  "Build & Push"          "build · push · build & deploy (Enter = all)"
    menu_row 6  "Registry"              "push · pull · mirror · import bundle"
    menu_row 7  "Release"               "promote · rollback · version history"
    echo " DATA & STORAGE"
    menu_row 8  "Backups & Restore"     "DB · MinIO · Vault · full project"
    menu_row 9  "Images & Bundles"      "save · load · transfer · delete"
    menu_row 10 "Volumes"               "persistent data volumes (careful)"
    menu_row 11 "Remote Transfer (SFTP)" "send/pull bundles·backups·files over SSH"
    echo " SYSTEM & UTILITY"
    menu_row 12 "Setup & Diagnostics"   "prereqs · validate · network mode · connectivity"
    menu_row 13 "Environment (.env)"    "view · edit · audit · drift"
    menu_row 14 "System & Host"         "action log · cleanup · daemon · force-kill (host-wide)"
    echo " ORCHESTRATION  (from the UAT control node)"
    menu_row 15 "Release Orchestration" "env sync · release to prod tiers over SSH"
    echo ""
    menu_row 0  "Exit" ""
    echo ""
    read -rp "Select Option : " OPTION
    case $OPTION in
        1) menu_service ;;
        2) menu_status ;;
        3) menu_toolbox ;;
        4) menu_flyway ;;
        5) menu_build ;;
        6) menu_registry ;;
        7) menu_release ;;
        8) menu_backup ;;
        9) menu_images ;;
        10) menu_volumes ;;
        11) menu_transfer ;;
        12) menu_setup ;;
        13) menu_env ;;
        14) menu_system ;;
        15) menu_orchestrate ;;
        0) exit 0 ;;
        *) error "Invalid option"; pause ;;
    esac
done
