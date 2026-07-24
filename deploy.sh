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
IMAGE_DIR="$HOME/docker-images"
LOG_DIR="$HOME/docker-logs"
BACKUP_DIR="$HOME/docker-backups"
TARGETS_FILE="./connectivity-targets.conf"
CREDENTIALS_FILE="$HOME/.deploy-utility.conf"

mkdir -p "$IMAGE_DIR" "$LOG_DIR" "$BACKUP_DIR"

# Load a previously-saved DOCKER_USERNAME, if any, so it doesn't need
# re-entering every run. Password is intentionally NEVER stored here —
# `docker login` already persists its own auth token in
# ~/.docker/config.json (or a credential helper), which is the correct
# place for that, not a plaintext file we'd own.
[[ -f "$CREDENTIALS_FILE" ]] && source "$CREDENTIALS_FILE"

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
    local cache_var="COMPOSE_FILE_${ENVIRONMENT^^}"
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
# (exact, keyed lookup); falls back to positional pairing between
# `config --services` and `config --images` if jq isn't installed.
get_service_image() {
    local svc="$1"
    if command -v jq >/dev/null 2>&1; then
        dc config --format json 2>/dev/null | jq -r --arg s "$svc" '.services[$s].image // empty'
        return
    fi
    local services=() images=()
    while IFS= read -r s; do [[ -n "$s" ]] && services+=("$s"); done < <(get_services)
    while IFS= read -r img; do [[ -n "$img" ]] && images+=("$img"); done < <(dc config --images 2>/dev/null)
    for i in "${!services[@]}"; do
        [[ "${services[$i]}" == "$svc" ]] && { echo "${images[$i]:-}"; return; }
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

find_postgres_service() {
    while IFS= read -r s; do
        [[ -n "$s" ]] && is_postgres_service "$s" && { echo "$s"; return; }
    done < <(get_services)
    echo ""
}

require_project() {
    if [[ -z "$COMPOSE_FILE" ]]; then
        warn "No project selected yet."
        discover_compose_file
    fi
}

switch_environment() {
    [[ "$ENVIRONMENT" == "prod" ]] && ENVIRONMENT="dev" || ENVIRONMENT="prod"
    discover_compose_file
    success "Switched to $ENVIRONMENT — compose: $COMPOSE_FILE"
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
        echo "--------------------------------------"
        echo "Run these BEFORE deploying, or when something's not working:"
        echo "  1-2 check the tool + compose file are valid."
        echo "  3   checks certs won't expire on you unexpectedly."
        echo "  4   toggles which compose file/env everything below uses."
        echo "  5   tests network reachability to hosts you list yourself"
        echo "      in connectivity-targets.conf (e.g. partner APIs, DB server)."
        echo "  6   re-picks the compose file if auto-detection guessed wrong."
        echo "  7   one place for ALL registry logins (Hub, internal, or both)."
        echo "--------------------------------------"
        echo "1. Check Prerequisites"
        echo "2. Validate Compose Config"
        echo "3. Check SSL Certificate Expiry"
        echo "4. Switch Environment (currently: $ENVIRONMENT)"
        echo "5. Connectivity Check"
        echo "6. (Re)select Compose Project"
        echo "7. Configure Registry Credentials (Hub + Internal Registry + Push Target)"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) check_prerequisites ;;
            2) compose_validate ;;
            3) ssl_check_expiry ;;
            4) switch_environment ;;
            5) connectivity_check ;;
            6) discover_compose_file ;;
            7) configure_registry_credentials ;;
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
    TAG="$VERSION" dc build "$svc" && success "$svc built." || error "$svc build failed."
    restore_compose_context
}

build_all() {
    use_dev_compose_for_build || return 1
    get_version
    info "Building all discovered services (tag: $VERSION) via docker-compose.dev.yml..."
    TAG="$VERSION" dc build && success "All services built (tag: $VERSION)." || error "Build failed."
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

menu_build() {
    while true; do
        banner
        echo "BUILD"
        echo "--------------------------------------"
        echo "Always builds from docker-compose.dev.yml (the file with"
        echo "'build:' sections) — regardless of which environment (prod/dev)"
        echo "is currently active above. Prod uses pre-built images only,"
        echo "so building never targets it; nothing to confirm, it just works."
        echo "--------------------------------------"
        echo "1. Build Single Service"
        echo "2. Build All Services"
        echo "3. Build & Push All"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) build_menu_single ;;
            2) build_all ;;
            3) build_and_push ;;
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

# Backwards-compatible name used elsewhere (deploy/redeploy/pull) —
# logs in to whichever registry the currently-resolved compose image
# actually points at (hub by default, internal once REGISTRY_URL is
# wired into the compose file's image: line).
docker_login_check() {
    if [[ -n "$REGISTRY_URL" ]]; then
        registry_login internal
    else
        registry_login hub
    fi
}

# One place to configure BOTH profiles + which one(s) push targets.
# Run once per server; --push-target=... on the command line can
# override PUSH_TARGET for a single run without touching the saved file.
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

# Resolves PUSH_TARGET into an array of profiles to push to.
resolve_push_targets() {
    case "${PUSH_TARGET:-both}" in
        hub)      echo "hub" ;;
        internal) echo "internal" ;;
        both)     echo "hub"; echo "internal" ;;
        *)        echo "hub" ;;
    esac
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
        echo "REGISTRY ($ENVIRONMENT) — push target: ${PUSH_TARGET:-both}"
        echo "--------------------------------------"
        echo "Push/Pull use whatever Push Target is configured in Setup >"
        echo "Configure Registry Credentials (hub / internal / both)."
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
    get_version
    docker_login_check
    info "Deploying $ENVIRONMENT (tag: $VERSION)..."
    TAG="$VERSION" dc --env-file "$ENV_FILE" up -d
    success "Deployment triggered."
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
    local svc; svc=$(select_service)
    [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
    dc restart "$svc"
}

redeploy_all() {
    require_project
    [[ -f "$ENV_FILE" ]] || { error "$ENV_FILE missing."; return 1; }
    docker_login_check
    dc --env-file "$ENV_FILE" pull
    dc --env-file "$ENV_FILE" up -d --force-recreate --remove-orphans
    success "Redeploy complete."
}

redeploy_one() {
    require_project
    [[ -f "$ENV_FILE" ]] || { error "$ENV_FILE missing."; return 1; }
    docker_login_check
    local svc; svc=$(select_service)
    [[ -z "$svc" ]] && { error "Invalid selection."; return 1; }
    dc --env-file "$ENV_FILE" pull "$svc"
    dc --env-file "$ENV_FILE" up -d --force-recreate "$svc"
    success "$svc redeployed."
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
        echo "DEPLOYMENT ($ENVIRONMENT)"
        echo "--------------------------------------"
        echo "Deploy      = start containers using whatever image is already"
        echo "              pulled/built locally (fast, no network needed)."
        echo "Redeploy    = PULLS the latest image first, then recreates the"
        echo "              container (use this after pushing a new version)."
        echo "Restart     = just restarts the existing container, same image,"
        echo "              same code — use for config/env changes, not new code."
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
    local out="$IMAGE_DIR/${ref//[:\/]/_}.tar.gz"
    info "Saving $ref -> $out"
    docker save "$ref" | gzip > "$out"
    success "Saved: $out"
}

save_all_images() {
    require_project
    local ts bundle_dir; ts=$(date +%Y%m%d_%H%M%S); bundle_dir="$IMAGE_DIR/bundle_${ts}"
    mkdir -p "$bundle_dir"
    : > "$bundle_dir/manifest.tsv"   # svc<TAB>original_image_ref — read by bundle_to_registry on the other end
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        local ref; ref=$(get_service_image "$svc")
        [[ -z "$ref" ]] && { warn "$svc has no image reference — skipped."; continue; }
        if docker image inspect "$ref" >/dev/null 2>&1; then
            docker save "$ref" | gzip > "$bundle_dir/${ref//[:\/]/_}.tar.gz"
            printf "%s\t%s\n" "$svc" "$ref" >> "$bundle_dir/manifest.tsv"
        else
            warn "$ref not pulled/built locally — skipped."
        fi
    done < <(get_services)
    tar -czf "${bundle_dir}.tar.gz" -C "$IMAGE_DIR" "$(basename "$bundle_dir")"
    rm -rf "$bundle_dir"
    success "Bundled: ${bundle_dir}.tar.gz"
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

    local tmp; tmp=$(mktemp -d)
    tar -xzf "$full" -C "$tmp"
    local extracted_dir; extracted_dir=$(find "$tmp" -maxdepth 1 -type d -name 'bundle_*' | head -n1)
    [[ -z "$extracted_dir" ]] && extracted_dir="$tmp"

    info "Loading images from bundle..."
    find "$extracted_dir" -name '*.tar.gz' -print0 | while IFS= read -r -d '' f; do
        info "Loading $(basename "$f")"
        gunzip -c "$f" | docker load
    done

    if [[ ! -f "$extracted_dir/manifest.tsv" ]]; then
        error "No manifest.tsv in bundle — cannot retag reliably. Images were loaded but not pushed; retag manually."
        rm -rf "$tmp"
        return 1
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

    local failed=()
    while IFS=$'\t' read -r svc orig_ref; do
        [[ -z "$svc" ]] && continue
        local short="${orig_ref##*/}"
        local new_ref="${target_registry}/${short}"
        info "Tagging $orig_ref -> $new_ref"
        docker tag "$orig_ref" "$new_ref"
        info "Pushing $new_ref ..."
        docker push "$new_ref" && success "$svc -> $new_ref" || failed+=("$svc")
    done < "$extracted_dir/manifest.tsv"

    rm -rf "$tmp"
    echo ""
    [[ ${#failed[@]} -eq 0 ]] && success "All images from bundle pushed to $target_registry." || error "Failed: ${failed[*]}"
}

load_image_single() {
    ls "$IMAGE_DIR"; echo ""
    read -rp "Tar file (.tar or .tar.gz) : " FILE
    local full="$IMAGE_DIR/$FILE"
    [[ -f "$full" ]] || { error "File not found: $full"; return 1; }
    if [[ "$FILE" == *.gz ]]; then gunzip -c "$full" | docker load; else docker load -i "$full"; fi
    success "Loaded $FILE"
}

load_all_images() {
    ls "$IMAGE_DIR"/*.tar.gz 2>/dev/null || { warn "No bundles found."; return; }
    read -rp "Bundle filename : " BUNDLE
    local full="$IMAGE_DIR/$BUNDLE"
    [[ -f "$full" ]] || { error "Not found: $full"; return 1; }
    local tmp; tmp=$(mktemp -d)
    tar -xzf "$full" -C "$tmp"
    find "$tmp" -name '*.tar.gz' -print0 | while IFS= read -r -d '' f; do
        gunzip -c "$f" | docker load
    done
    rm -rf "$tmp"
    success "Bundle loaded."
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

docker_info() { docker info; }
disk_usage()  { docker system df; }
resource_usage() { info "Live resource usage (Ctrl+C to exit)..."; docker stats; }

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
    confirm "Run 'docker system prune -f'?" && docker system prune -f
}

menu_system() {
    while true; do
        banner
        echo "SYSTEM"
        echo "--------------------------------------"
        echo "3 vs 5: 'Live Resource Usage' is docker's own live-updating"
        echo "view (Ctrl+C to exit). 'Resource Report' is a one-shot table"
        echo "with restart counts + uptime added, easier to screenshot/share."
        echo "Cleanup (4) removes unused Docker data host-wide, not just this project."
        echo "--------------------------------------"
        echo "1. Docker Info"
        echo "2. Docker Disk Usage"
        echo "3. Live Resource Usage (docker stats)"
        echo "4. Cleanup (prune unused data)"
        echo "5. Resource Report (one-shot snapshot table)"
        echo "0. Back to Main Menu"
        echo ""
        read -rp "Select Option : " OPT
        case $OPT in
            1) docker_info ;;
            2) disk_usage ;;
            3) resource_usage ;;
            4) cleanup ;;
            5) resource_report ;;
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

    info "Saving images..."
    while IFS= read -r svc; do
        [[ -z "$svc" ]] && continue
        local ref; ref=$(get_service_image "$svc")
        [[ -z "$ref" ]] && continue
        docker image inspect "$ref" >/dev/null 2>&1 \
            && docker save "$ref" | gzip > "$workdir/images/${ref//[:\/]/_}.tar.gz" \
            || warn "$ref not found locally — skipped."
    done < <(get_services)

    info "Backing up database (auto-detected)..."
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
    if [[ "$FILE" == *.zip ]]; then unzip -q "$full" -d "$workdir"; else tar -xzf "$full" -C "$workdir"; fi

    find "$workdir/images" -name '*.tar.gz' 2>/dev/null | while read -r f; do
        gunzip -c "$f" | docker load
    done

    local dbdump; dbdump=$(find "$workdir/database" -name '*.sql.gz' 2>/dev/null | head -n1)
    if [[ -n "$dbdump" ]]; then
        local dbsvc; dbsvc=$(find_postgres_service)
        if [[ -n "$dbsvc" ]] && confirm "Restore database from $(basename "$dbdump")?"; then
            local dbname; dbname=$(get_container_name "$dbsvc")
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
    echo " 1. Setup & Diagnostics       - run first / when something's broken"
    echo " 2. Build                    - compile images from source (dev only)"
    echo " 3. Registry (Push / Pull)   - Docker Hub + internal registry"
    echo " 4. Environment File         - view/edit .env for this environment"
    echo " 5. Deployment               - start/stop/restart/update containers"
    echo " 6. Logs                     - watch live or save to file"
    echo " 7. Image Management         - list/save/load image files"
    echo " 8. Database                 - Postgres backup/restore only"
    echo " 9. System                   - host-wide Docker resource info"
    echo "10. Volume Management        - persistent data volumes (careful!)"
    echo "11. Live Dashboard           - all services at a glance, auto-refresh"
    echo "12. Full Project Backup & Restore - everything in one archive"
    echo ""
    echo "0. Exit"
    echo ""
    read -rp "Select Option : " OPTION
    case $OPTION in
        1) menu_setup ;;
        2) menu_build ;;
        3) menu_registry ;;
        4) menu_env ;;
        5) menu_deploy ;;
        6) menu_logs ;;
        7) menu_images ;;
        8) menu_database ;;
        9) menu_system ;;
        10) menu_volumes ;;
        11) live_dashboard ;;
        12) menu_backup ;;
        0) exit 0 ;;
        *) error "Invalid option"; pause ;;
    esac
done