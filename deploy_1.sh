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

[[ -f "$CREDENTIALS_FILE" ]] && source "$CREDENTIALS_FILE"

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

ENV_LABELS_FILE="$HOME/.deploy-environments.conf"
DEFAULT_ENV_LABELS=(dev uat prod-db prod-admin prod-client)

COMPOSE_FILE_OPEN=""
COMPOSE_FILE_PRIVATE=""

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
    read -rp "$(echo -e "${C_YELLOW}${msg} [y/N]: ${C_RESET}")" REPLY
    [[ "$REPLY" =~ ^[Yy]$ ]]
}

# --- Shared helpers (dedup + consistent messages) ---

# Pick a service (menu goes to stderr); prints the name or errors and returns 1.
pick_service() {
    local s; s=$(select_service)
    [[ -z "$s" ]] && { error "Invalid selection." >&2; return 1; }
    echo "$s"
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
    echo "========================================================"
    echo "        Universal Docker Compose Deployment Utility"
    echo "========================================================"
    echo "Environment : $ENVIRONMENT   (network: $NETWORK_MODE)"
    echo "Project Dir : ${PROJECT_DIR:-<not selected>}"
    echo "Compose     : ${COMPOSE_FILE:-<not selected>}"
    echo "Env File    : ${ENV_FILE:-<not selected>}"
    echo "Registry    : $([[ "$NETWORK_MODE" == "private" ]] && echo "Internal (${REGISTRY_URL:-<set in Setup>})" || echo "Docker Hub") (${DOCKER_USERNAME:-<not set — see Setup>})"
    echo "========================================================"
    echo ""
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
    success "Network: $NETWORK_MODE | env: $ENVIRONMENT | compose: $COMPOSE_FILE"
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
        info "Tip: grep it for leftover '\${' to catch unresolved variables."
    else
        error "Compose file failed to resolve:"; cat /tmp/compose_err.log
    fi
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
        echo "--------------------------------------------------------"
        echo "Run before deploying, or when something isn't working."
        echo "Option 4 sets network mode (open/private) + label — it drives the"
        echo "registry, whether builds run, and which compose file is used."
        echo "--------------------------------------------------------"
        echo "1. Check Prerequisites            docker · compose · jq · project"
        echo "2. Validate Compose Config        resolve compose + .env"
        echo "3. Check SSL Certificate Expiry"
        echo "4. Switch Network Mode / Label    now: $NETWORK_MODE / $ENVIRONMENT"
        echo "5. Connectivity Check             hosts in connectivity-targets.conf"
        echo "6. (Re)select Compose Project     if auto-detection guessed wrong"
        echo "7. Configure Registry Credentials Hub · internal · push target"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) check_prerequisites ;;
            2) compose_validate ;;
            3) ssl_check_expiry ;;
            4) set_context ;;
            5) connectivity_check ;;
            6) discover_compose_file ;;
            7) configure_registry_credentials ;;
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
        error "Compose did not resolve — cannot read build info:"
        printf '%s\n' "$err" | grep -iE 'error|not found|no such|cannot|invalid|failed' | tail -6
        warn "Fix before building:"
        warn "  • a .env file must sit next to $COMPOSE_FILE (services use 'env_file: .env')"
        warn "  • run this from the repo checkout where the build-context folders exist"
        warn "    (p9Ekyc_Web, p9EkycService, p9Ekyc_AdminWeb, p9EkycAdmin, db)"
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

build_menu_single() {
    use_dev_compose_for_build || return 1
    local svc; svc=$(select_service)
    if [[ -z "$svc" ]]; then
        error "Invalid selection."
        restore_compose_context
        return 1
    fi
    get_version
    build_service_raw "$svc" "$VERSION"
    local rc=$?
    [[ $rc -eq 0 ]] && success "$svc built."
    [[ $rc -eq 1 ]] && error "$svc build failed."
    restore_compose_context
}

build_all() {
    use_dev_compose_for_build || return 1
    get_version
    local own_log=0
    [[ -z "$RUN_LOG" ]] && { open_run_log "build"; own_log=1; }
    logboth "Building all discovered services (tag: $VERSION) from $COMPOSE_FILE"
    echo "--------------------------------------------------------"
    local built=() skipped=() failed=()
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        build_service_raw "$svc" "$VERSION"
        case $? in
            0) built+=("$svc");   logboth "[$svc] BUILT ${C_GREEN}OK${C_RESET} (tag: $VERSION)" ;;
            2) skipped+=("$svc"); logboth "[$svc] skipped (image-only, nothing to build)" ;;
            *) failed+=("$svc");  logboth "[$svc] ${C_RED}BUILD FAILED${C_RESET}" ;;
        esac
    done < <(get_services)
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
    [[ ${#failed[@]} -eq 0 ]]
}

_collect_services() {
    local -n _out="$1"; _out=()
    local s; while IFS= read -r s; do [[ -n "$s" ]] && _out+=("$s"); done < <(get_services)
}

build_and_push() {
    open_run_log "build-push"
    build_all
    use_dev_compose_for_build || { RUN_LOG=""; return 1; }
    local all; _collect_services all
    push_built_services "${all[@]}"
    local rc=$?
    restore_compose_context
    [[ $rc -eq 0 ]] && success "Build & Push completed (tag: $VERSION)." || error "Some pushes failed — see summary above."
    [[ -n "$RUN_LOG" ]] && info "Full log: $RUN_LOG"
    RUN_LOG=""
}

push_menu_single() {
    use_dev_compose_for_build || return 1
    local svc; svc=$(select_service)
    [[ -z "$svc" ]] && { error "Invalid selection."; restore_compose_context; return 1; }
    get_version
    open_run_log "push"
    push_built_services "$svc"
    local rc=$?
    restore_compose_context
    [[ $rc -eq 0 ]] && success "Push complete (tag: $VERSION)." || error "Push failed — see summary above."
    [[ -n "$RUN_LOG" ]] && info "Full log: $RUN_LOG"
    RUN_LOG=""
}

push_all_built() {
    use_dev_compose_for_build || return 1
    get_version
    open_run_log "push"
    local all; _collect_services all
    push_built_services "${all[@]}"
    local rc=$?
    restore_compose_context
    [[ $rc -eq 0 ]] && success "Push complete (tag: $VERSION)." || error "Some pushes failed — see summary above."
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

build_and_deploy_all() {
    require_project
    ensure_dev_for_combo || return 1
    get_version
    info "Building all services (tag: $VERSION) and deploying..."
    local failed=()
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        build_service_raw "$svc" "$VERSION"
        [[ $? -eq 1 ]] && failed+=("$svc")
    done < <(get_services)
    if [[ ${#failed[@]} -gt 0 ]]; then
        error "Build failed for: ${failed[*]} — not deploying."
        return 1
    fi
    TAG="$VERSION" dc up -d && success "Built & deployed all services." || error "Deploy failed."
}

build_and_deploy_one() {
    require_project
    ensure_dev_for_combo || return 1
    local svc; svc=$(pick_service) || return 1
    get_version
    info "Building $svc (tag: $VERSION) and redeploying it..."
    build_service_raw "$svc" "$VERSION"
    local rc=$?
    [[ $rc -eq 1 ]] && { error "$svc build failed."; return 1; }
    [[ $rc -eq 2 ]] && { error "$svc has no build context — nothing to build."; return 1; }
    TAG="$VERSION" dc up -d --force-recreate "$svc" && success "$svc built & deployed." || error "Deploy failed for $svc."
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
        echo "BUILD  (open network only)"
        echo "--------------------------------------------------------"
        echo "Always builds from docker-compose.dev.yml, whatever mode is active."
        echo "Push (4-5) pushes already-built images (no rebuild). Build & Deploy"
        echo "(6-7) builds AND starts in one step. Verify contexts with 8 first."
        echo "--------------------------------------------------------"
        echo "1. Build Single Service"
        echo "2. Build All Services"
        echo "3. Build & Push All                build then push (logged)"
        echo "4. Push Single Service             already built, no rebuild"
        echo "5. Push All Services               already built, no rebuild"
        echo "6. Build & Deploy All"
        echo "7. Build & Deploy Single Service"
        echo "8. Show Resolved Build Contexts    verify folders before building"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) build_menu_single ;;
            2) build_all ;;
            3) build_and_push ;;
            4) push_menu_single ;;
            5) push_all_built ;;
            6) build_and_deploy_all ;;
            7) build_and_deploy_one ;;
            8) show_build_contexts ;;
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

save_all_registry_config() {
    {
        [[ -n "${DOCKER_USERNAME:-}" ]]   && echo "DOCKER_USERNAME=\"$DOCKER_USERNAME\""
        [[ -n "${DOCKER_PASSWORD:-}" ]]   && echo "DOCKER_PASSWORD=\"$DOCKER_PASSWORD\""
        [[ -n "${REGISTRY_URL:-}" ]]      && echo "REGISTRY_URL=\"$REGISTRY_URL\""
        [[ -n "${REGISTRY_USERNAME:-}" ]] && echo "REGISTRY_USERNAME=\"$REGISTRY_USERNAME\""
        [[ -n "${REGISTRY_PASSWORD:-}" ]] && echo "REGISTRY_PASSWORD=\"$REGISTRY_PASSWORD\""
        [[ -n "${PUSH_TARGET:-}" ]]       && echo "PUSH_TARGET=\"$PUSH_TARGET\""
    } > "$CREDENTIALS_FILE"
    chmod 600 "$CREDENTIALS_FILE"
    success "Saved to $CREDENTIALS_FILE (mode 600)."
}

docker_login_check() {
    if [[ "$NETWORK_MODE" == "private" ]]; then
        registry_login internal
    else
        registry_login hub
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
}

pull_images() {
    require_project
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

    local failed=()
    while IFS= read -r svc; do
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

mirror_image() {
    local target="${REGISTRY_URL:-}"
    if [[ -z "$target" ]]; then
        read -rp "Internal registry URL (e.g. 10.204.30.X:5000): " target
        [[ -z "$target" ]] && { error "Registry URL required."; return 1; }
    fi
    read -rp "Image to mirror from Hub (e.g. postgres:15.8-alpine): " src
    [[ -z "$src" ]] && { error "No image given."; return 1; }

    registry_login hub      || warn "Hub login failed — continuing (public images may still pull anonymously)."
    registry_login internal || { error "Internal registry login failed — cannot push."; return 1; }

    info "Pulling $src from Hub..."
    docker pull "$src" || { error "Pull failed for $src."; return 1; }
    local dest="${target}/${src##*/}"
    docker tag "$src" "$dest"
    info "Pushing $dest ..."
    docker push "$dest" && success "Mirrored $src -> $dest" || { error "Push failed."; return 1; }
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

menu_registry() {
    while true; do
        banner
        echo "REGISTRY ($ENVIRONMENT) — push target: ${PUSH_TARGET:-mode default}"
        echo "--------------------------------------------------------"
        echo "Push/Pull follow your network mode: open -> Docker Hub,"
        echo "private -> internal registry. Move images across the air-gap:"
        echo "both reachable -> Sync (3); air-gapped -> Save bundle (Image Mgmt)"
        echo "-> SFTP -> Import (4). Mirror (5) pre-seeds one base image."
        echo "--------------------------------------------------------"
        echo "1. Push Images                     built/local images -> target"
        echo "2. Pull Images                     target -> this host"
        echo "3. Sync Hub -> Registry            needs both reachable"
        echo "4. Import Bundle -> Registry       after SFTP transfer"
        echo "5. Mirror an Image (Hub -> reg)    e.g. a new base image"
        echo "6. Registry Status                 show current config"
        echo "7. Test Registry Connectivity"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) push_images ;;
            2) pull_images ;;
            3) sync_hub_to_registry ;;
            4) bundle_to_registry ;;
            5) mirror_image ;;
            6) registry_status ;;
            7) test_registry_connectivity ;;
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
    info "DRIFT = .env differs from the running container — Deployment > Redeploy to apply."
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
        echo "$extra" | while read -r k; do [[ -n "$k" ]] && echo -e "  ${C_YELLOW}EXTRA${C_RESET}   $k (in .env, not interpolated in compose — may still be passed via env_file)"; done
    else
        info "No extra keys in .env."
    fi
    echo ""
    info "MISSING with an inline \${VAR:-default} in compose is OK; the rest resolve empty at deploy."
}

menu_env() {
    while true; do
        banner
        echo "ENVIRONMENT"
        echo "--------------------------------------------------------"
        echo "Acts on the active env file: $ENV_FILE"
        echo "(switch env/network in Setup > Switch Network Mode)."
        echo "--------------------------------------------------------"
        echo "1. Env Status         list which keys are set / empty"
        echo "2. Env Show All       values, secrets masked"
        echo "3. Env Edit           open in an editor"
        echo "4. Env Sync Check     running containers vs .env — find drift"
        echo "5. Env Audit          compose-required vs .env — missing/extra"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) env_status ;;
            2) env_show_all ;;
            3) env_edit ;;
            4) env_sync_check ;;
            5) env_audit ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}


# --- Deployment ---
deploy() {
    need_project_env || return 1
    get_version_for_deploy || return 1
    docker_login_check
    info "Deploying $ENVIRONMENT (tag: $VERSION)..."
    if TAG="$VERSION" dc --env-file "$ENV_FILE" up -d; then
        record_deployed_version "$VERSION" "deploy"
        success "Deployment triggered (tag: $VERSION)."
    else
        error "Deploy failed."
    fi
}

stop_app() {
    require_project
    confirm "Stop and remove all $ENVIRONMENT containers?" || return
    dc down
}

restart_app() {
    require_project
    dc restart
}

restart_one() {
    require_project
    local svc; svc=$(pick_service) || return 1
    dc restart "$svc"
}

redeploy_all() {
    need_project_env || return 1
    docker_login_check
    get_version_for_deploy || return 1
    TAG="$VERSION" dc --env-file "$ENV_FILE" pull
    if TAG="$VERSION" dc --env-file "$ENV_FILE" up -d --force-recreate --remove-orphans; then
        record_deployed_version "$VERSION" "redeploy-all"
        success "Redeploy complete (tag: $VERSION)."
    else
        error "Redeploy failed."
    fi
}

redeploy_one() {
    need_project_env || return 1
    docker_login_check
    local svc; svc=$(pick_service) || return 1
    get_version_for_deploy || return 1
    TAG="$VERSION" dc --env-file "$ENV_FILE" pull "$svc"
    if TAG="$VERSION" dc --env-file "$ENV_FILE" up -d --force-recreate "$svc"; then
        record_deployed_version "$VERSION" "redeploy-$svc"
        success "$svc redeployed (tag: $VERSION)."
    else
        error "$svc redeploy failed."
    fi
}

# One-step private update: pull new images, run migrations, then recreate.
# Migrations run BEFORE recreate and abort the update if they fail, so a bad
# migration never leaves half-updated app containers running.
update_stack() {
    need_project_env || return 1
    docker_login_check
    get_version_for_deploy || return 1
    info "Update ($ENVIRONMENT, tag: $VERSION): pull -> migrate -> recreate"

    if ! TAG="$VERSION" dc --env-file "$ENV_FILE" pull; then
        error "Pull failed — nothing changed."; return 1
    fi
    if get_services | grep -qx flyway; then
        info "Running Flyway migrations before recreate..."
        run_flyway migrate || { error "Migration failed — aborting update (containers not recreated)."; return 1; }
    fi
    if TAG="$VERSION" dc --env-file "$ENV_FILE" up -d --force-recreate --remove-orphans; then
        record_deployed_version "$VERSION" "update(pull+migrate+recreate)"
        success "Update complete (tag: $VERSION)."
    else
        error "Recreate failed."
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
    local svc; svc=$(pick_service) || return 1
    local name; name=$(require_running "$svc") || return 1
    info "Opening shell in $name (type 'exit' to leave)..."
    docker exec -it "$name" sh -c "command -v bash >/dev/null 2>&1 && exec bash || exec sh"
}

test_container_config() {
    require_project
    local svc; svc=$(pick_service) || return 1
    local name; name=$(require_running "$svc") || return 1
    if docker exec "$name" sh -c 'command -v nginx' >/dev/null 2>&1; then
        info "Testing nginx config inside $name ..."
        docker exec "$name" nginx -t
    else
        warn "No 'nginx' binary found in $name — nothing to validate here."
    fi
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

menu_deploy() {
    while true; do
        banner
        echo "DEPLOYMENT ($ENVIRONMENT) — pulling from: $([[ "$NETWORK_MODE" == "private" ]] && echo "Internal Registry ($REGISTRY_URL)" || echo "Docker Hub")"
        echo "--------------------------------------------------------"
        echo "Deploy   = start with the image already local (no network)."
        echo "Redeploy = pull the latest image, then recreate (after a push)."
        echo "Restart  = same image + code; use only for config/env changes."
        echo "New code: private (registry) -> Redeploy pulls it; open (source)"
        echo "-> Build > Build & Deploy ('pull' can't fetch source)."
        echo "--------------------------------------------------------"
        echo " 1. Deploy                     start from local image"
        echo " 2. Stop                       stop + remove containers"
        echo " 3. Restart All"
        echo " 4. Restart Single Service"
        echo " 5. Redeploy All               pull + recreate"
        echo " 6. Redeploy One Service"
        echo " 7. Update (pull + migrate + recreate)   private update flow"
        echo " 8. Health Check / Status"
        echo " 9. Shell Into a Container"
        echo "10. Test Container Config      auto-detects nginx"
        echo "11. Inspect Container"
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
            7) update_stack ;;
            8) health_check ;;
            9) shell_into_container ;;
            10) test_container_config ;;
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

logs_dump_all() {
    require_project
    local ts out; ts=$(date +%Y%m%d_%H%M%S); out="$LOG_DIR/${ENVIRONMENT}_all_${ts}.log"
    dc logs --no-color --timestamps > "$out"
    success "Saved: $out"
}

logs_dump_one() {
    require_project
    local svc; svc=$(pick_service) || return 1
    local ts out; ts=$(date +%Y%m%d_%H%M%S); out="$LOG_DIR/${ENVIRONMENT}_${svc}_${ts}.log"
    dc logs --no-color --timestamps "$svc" > "$out"
    success "Saved: $out"
}

# Show the single persistent action log (build/push/update history).
view_deploy_log() {
    require_project
    local f="$LOG_DIR/deploy.log"
    [[ -f "$f" ]] || { warn "No deploy.log yet ($f)."; return; }
    if command -v less >/dev/null 2>&1; then "${PAGER:-less}" +G "$f"; else tail -n 200 "$f"; fi
}

menu_logs() {
    while true; do
        banner
        echo "LOGS ($ENVIRONMENT)"
        echo "--------------------------------------------------------"
        echo "Live = stream in real time (Ctrl+C to stop, nothing saved)."
        echo "Dump = one-shot snapshot saved to a file in $LOG_DIR"
        echo "deploy.log = this tool's own build/push/update history."
        echo "--------------------------------------------------------"
        echo "1. Live Logs           all services"
        echo "2. Live Logs           single service"
        echo "3. Dump Logs to File   all services"
        echo "4. Dump Logs to File   single service"
        echo "5. View deploy.log     build/push/update history"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) logs_all ;;
            2) logs_one ;;
            3) logs_dump_all ;;
            4) logs_dump_one ;;
            5) view_deploy_log ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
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

save_image_single() {
    require_project
    local svc; svc=$(pick_service) || return 1
    local ref; ref=$(get_service_image "$svc")
    [[ -z "$ref" ]] && { error "No image configured for $svc."; return 1; }
    if ! docker image inspect "$ref" >/dev/null 2>&1; then
        error "$ref not present locally — build or pull it first."
        return 1
    fi
    local out="$SINGLE_DIR/${ref//[:\/]/_}.tar.gz"
    info "Saving $ref -> $out"
    ( docker save "$ref" | gzip > "$out" ) & spinner $! "Saving $ref"
    if wait $!; then
        success "Saved: $(basename "$out") ($(du -h "$out" 2>/dev/null | cut -f1))"
    else
        error "Save failed."
        rm -f "$out"
        return 1
    fi
}

save_all_images() {
    require_project
    open_run_log "bundle-save"
    local ts base bundle_dir; ts=$(date +%Y%m%d_%H%M%S)
    base="${ENVIRONMENT}_bundle_${ts}"
    bundle_dir="$BUNDLE_DIR/$base"
    mkdir -p "$bundle_dir"
    : > "$bundle_dir/manifest.tsv"   # svc<TAB>original_image_ref — read by bundle_to_registry on the other end
    logboth "Saving images for bundle ($ENVIRONMENT)..."
    echo "--------------------------------------------------------"

    local saved=0
    while IFS= read -r svc; do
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
    done < <(get_services)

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
    info "SFTP this single file to the private-network server, then use"
    info "Registry > Import Bundle -> Registry there — nothing else is manual."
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

load_image_single() {
    require_project
    local full; full=$(pick_saved_image) || return 1
    local FILE; FILE=$(basename "$full")
    info "Loading $FILE ..."
    local ok=1
    if [[ "$FILE" == *.gz ]]; then
        ( gunzip -c "$full" | docker load ) || ok=0
    else
        docker load -i "$full" || ok=0
    fi
    [[ $ok -eq 1 ]] && success "Loaded $FILE" || error "Load failed for $FILE"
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
        echo "1. List Images (local docker)"
        echo "2. List Saved Bundles         transfer bundles (size + date)"
        echo "3. List Saved Image Tars      single saved images (size + date)"
        echo "4. Save Single Image"
        echo "5. Save ALL Images            creates the transfer bundle"
        echo "6. Load Single Image          pick from list"
        echo "7. Load ALL Images            from bundle, local load only"
        echo "8. Delete Saved Bundle/Image  pick from list — irreversible"
        echo "9. Delete ALL Saved (by type)  bundles / singles / all — irreversible"
        echo "10. Remove Docker Image       pick from list — irreversible"
        echo "11. Docker Image Info         expected vs actual per service"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) list_images ;;
            2) list_bundles ;;
            3) list_saved_images ;;
            4) save_image_single ;;
            5) save_all_images ;;
            6) load_image_single ;;
            7) load_all_images ;;
            8) delete_archive ;;
            9) delete_all_archives ;;
            10) remove_image ;;
            11) docker_image_info ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
}


# --- Database Migrations (Flyway) ---
run_flyway() {
    need_project_env || return 1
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
    confirm "This OVERWRITES data in $svc. Continue?" || return
    ( gunzip -c "$full" | docker exec -i "$name" sh -c 'psql -U "$POSTGRES_USER" "$POSTGRES_DB"' >/dev/null ) & spinner $! "Restoring into $svc"
    if wait $!; then success "Restore complete."; else error "Restore failed."; fi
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

menu_database() {
    while true; do
        banner
        echo "DATABASE & STORAGE ($ENVIRONMENT)"
        echo "--------------------------------------------------------"
        echo "All services auto-detect: Postgres (POSTGRES_USER), MinIO"
        echo "(MINIO_ROOT_USER), Vault (VAULT_ADDR). Backups -> $BACKUP_DIR"
        echo "MinIO needs the minio/mc image; Vault uses a Raft snapshot."
        echo "--------------------------------------------------------"
        echo "1. Backup Database    Postgres (pg_dump)"
        echo "2. Restore Database   overwrites current data — irreversible"
        echo "3. Backup MinIO       object storage (KYC documents)"
        echo "4. Restore MinIO      overwrites matching objects"
        echo "5. Backup Vault       Raft snapshot"
        echo "6. Restore Vault      overwrites current state — irreversible"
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
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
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

menu_docker_service() {
    while true; do
        banner
        echo "DOCKER HOST MANAGEMENT"
        echo "--------------------------------------------------------"
        echo "HOST-WIDE, not scoped to this project. Daemon stop/restart and"
        echo "force-kill/remove affect ALL containers on this host, every"
        echo "project — double-check before confirming anything here."
        echo "--------------------------------------------------------"
        echo " 1. Docker Daemon Status"
        echo " 2. Start Docker Daemon"
        echo " 3. Stop Docker Daemon              host-wide"
        echo " 4. Restart Docker Daemon           host-wide"
        echo " 5. Enable Docker on Boot"
        echo " 6. Show Docker Daemon Logs"
        echo " 7. Show Daemon Config              /etc/docker/daemon.json"
        echo " 8. Force Kill a Container          host-wide"
        echo " 9. Force Kill ALL Containers       host-wide — irreversible"
        echo "10. Force Remove a Container        host-wide"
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

menu_system() {
    while true; do
        banner
        echo "SYSTEM"
        echo "--------------------------------------------------------"
        echo "For live per-service CPU/MEM + health, use Live Dashboard."
        echo "Cleanup (2) prunes unused Docker data host-wide. Clean Old"
        echo "Data (4) trims THIS project's .deploy-data/ by age."
        echo "--------------------------------------------------------"
        echo "1. Docker Disk Usage"
        echo "2. Cleanup                 prune unused Docker data (host-wide)"
        echo "3. Resource Report         one-shot CPU/MEM/uptime table"
        echo "4. Clean Old Data          logs/backups/bundles by age"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) disk_usage ;;
            2) cleanup ;;
            3) resource_report ;;
            4) clean_old_deploy_data ;;
            0) return ;;
            *) error "Invalid option" ;;
        esac
        pause
    done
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
        echo "FULL BACKUP & RESTORE ($ENVIRONMENT)"
        echo "--------------------------------------------------------"
        echo "The 'everything' archive: images + DB + logs + env + compose,"
        echo "in one file in $BACKUP_DIR. For routine DB-only backups use the"
        echo "Database menu (faster). Contains secrets — store securely."
        echo "--------------------------------------------------------"
        echo "1. Full Backup"
        echo "2. Full Restore       overwrites current DB/config — irreversible"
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

require_docker || warn "Continuing, but Docker actions will fail until the daemon is up."
discover_compose_file   # initial project selection on startup

menu_row() { printf "  %2s. %-24s %s\n" "$1" "$2" "$3"; }


# --- Main menu ---
while true; do
    banner
    echo "MAIN MENU"
    echo "========================================================"
    echo
    echo " Setup"
    menu_row 1  "Setup & Diagnostics"    "run first / when things break"
    menu_row 2  "Environment"            "view · edit · audit · drift-check .env"
    echo "----------------------------------------------------------------------------------------------------------------"
    echo " Build & Release  (open network)"
    menu_row 3  "Build"                  "build images from source"
    menu_row 4  "Registry"               "push · pull · mirror · transfer bundles"
    menu_row 5  "Release Management"     "promote · rollback · version history"
    echo "----------------------------------------------------------------------------------------------------------------"
    echo " Deploy & Operate"
    menu_row 6  "Deployment"             "start · stop · restart · update"
    menu_row 7  "Database Migrations"    "Flyway: migrate · info · validate · repair"
    menu_row 8  "Logs"                   "live tail or dump to file"
    menu_row 9  "Live Dashboard"         "all services at a glance, auto-refresh"
    echo "----------------------------------------------------------------------------------------------------------------"
    echo " Data"
    menu_row 10 "Database & Storage"     "Postgres · MinIO · Vault backup/restore"
    menu_row 11 "Full Backup & Restore"  "images + DB + env + compose in one archive"
    menu_row 12 "Volume Management"      "persistent data volumes (careful)"
    echo "----------------------------------------------------------------------------------------------------------------"
    echo " Host & Images"
    menu_row 13 "Image Management"       "save · load · transfer bundles"
    menu_row 14 "System"                 "disk · cleanup · resources"
    menu_row 15 "Docker Host Management" "daemon control · force-kill (host-wide)"
    echo "----------------------------------------------------------------------------------------------------------------"
    echo ""
    menu_row 0  "Exit" ""
    echo ""
    read -rp "Select Option : " OPTION
    case $OPTION in
        1) menu_setup ;;
        2) menu_env ;;
        3) menu_build ;;
        4) menu_registry ;;
        5) menu_release ;;
        6) menu_deploy ;;
        7) menu_flyway ;;
        8) menu_logs ;;
        9) live_dashboard ;;
        10) menu_database ;;
        11) menu_backup ;;
        12) menu_volumes ;;
        13) menu_images ;;
        14) menu_system ;;
        15) menu_docker_service ;;
        0) exit 0 ;;
        *) error "Invalid option"; pause ;;
    esac
done
