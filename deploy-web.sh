#!/usr/bin/env bash
# ============================================================================
# deploy-web.sh — serve the interactive deploy.sh menu in a web browser.
#
# WHAT THIS IS
#   A thin wrapper that runs deploy.sh inside ttyd (https://github.com/tsl0922/ttyd),
#   which exposes the terminal over HTTP + WebSocket (xterm.js in the browser).
#   deploy.sh itself is UNCHANGED — this only launches it. Everything works as in
#   the terminal: menus, colours, hidden password prompts, the live dashboard, and
#   `docker exec -it` shells.
#
# QUICK START (safe default — localhost only)
#   ./deploy-web.sh
#   # then, from your laptop, tunnel and open the browser:
#   ssh -L 7681:localhost:7681 <user>@<this-host>
#   #   http://localhost:7681
#
# EXPOSE ON THE LAN (requires credentials — see security note below)
#   WEB_BIND=<this-host-ip> WEB_USER=admin WEB_PASS='StrongPass123' ./deploy-web.sh
#
# WITH TLS (built-in)
#   WEB_TLS_CERT=/path/domain.crt WEB_TLS_KEY=/path/domain.key \
#     WEB_BIND=<ip> WEB_USER=admin WEB_PASS='...' ./deploy-web.sh
#
# CONFIG (all via environment variables)
#   WEB_BIND      interface to bind        (default 127.0.0.1 — loopback only)
#   WEB_PORT      port                     (default 7681)
#   WEB_USER      basic-auth username      (required when WEB_BIND is not loopback)
#   WEB_PASS      basic-auth password      (required when WEB_BIND is not loopback)
#   WEB_TLS_CERT  TLS certificate file     (optional; set with WEB_TLS_KEY)
#   WEB_TLS_KEY   TLS private key file     (optional; set with WEB_TLS_CERT)
#   WEB_TARGET    script to serve          (default ./deploy.sh next to this file)
#
# SECURITY — READ THIS
#   A browser terminal grants FULL interactive control of docker, ssh and any
#   secrets this host can reach — as the user that runs this script. Therefore:
#     * Default binds to 127.0.0.1 only (nothing is opened on the network).
#     * Binding to any other address WITHOUT WEB_USER/WEB_PASS is REFUSED.
#     * Prefer the SSH-tunnel workflow, or put TLS + auth (or an nginx reverse
#       proxy) in front of it. Keep it behind a VPN / internal network.
#   Passwords typed into deploy.sh are still prompted in-terminal and never
#   stored on disk (unchanged deploy.sh behaviour).
# ============================================================================
set -uo pipefail

# --- Locate ourselves so relative paths in deploy.sh resolve (e.g.
#     ./connectivity-targets.conf, compose auto-discovery). Same idiom as
#     backup-cron.sh. --------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || { echo "FATAL: cannot cd to $SCRIPT_DIR" >&2; exit 1; }

# --- Config with safe defaults ---------------------------------------------
WEB_BIND="${WEB_BIND:-127.0.0.1}"
WEB_PORT="${WEB_PORT:-7681}"
WEB_USER="${WEB_USER:-}"
WEB_PASS="${WEB_PASS:-}"
WEB_TLS_CERT="${WEB_TLS_CERT:-}"
WEB_TLS_KEY="${WEB_TLS_KEY:-}"
WEB_TARGET="${WEB_TARGET:-$SCRIPT_DIR/deploy.sh}"

C_RESET="\033[0m"; C_RED="\033[31m"; C_GREEN="\033[32m"; C_YELLOW="\033[33m"
info()  { echo -e "${C_GREEN}[deploy-web]${C_RESET} $*"; }
warn()  { echo -e "${C_YELLOW}[deploy-web]${C_RESET} $*"; }
die()   { echo -e "${C_RED}[deploy-web] FATAL:${C_RESET} $*" >&2; exit 1; }

# --- Preconditions ----------------------------------------------------------
[[ -f "$WEB_TARGET" ]] || die "target script not found: $WEB_TARGET"

if ! command -v ttyd >/dev/null 2>&1; then
    warn "ttyd is not installed / not on PATH. Install it, then re-run:"
    cat >&2 <<'EOF'
    Debian/Ubuntu : sudo apt-get update && sudo apt-get install -y ttyd
    RHEL/CentOS   : sudo yum install -y epel-release && sudo yum install -y ttyd
    Static binary : download from https://github.com/tsl0922/ttyd/releases
                    (e.g. ttyd.x86_64), chmod +x, move to /usr/local/bin/ttyd
    Windows       : run this under WSL and install ttyd there (Git Bash has no
                    native ttyd). deploy.sh already handles Windows paths via cygpath.
EOF
    exit 1
fi

# --- $HOME sanity (deploy.sh persists config under $HOME) -------------------
if [[ -z "${HOME:-}" || ! -d "$HOME" ]]; then
    warn "\$HOME is unset or missing — deploy.sh saves ~/.deploy-*.conf there."
    warn "Set HOME to a writable dir if you want settings to persist between runs."
elif [[ ! -w "$HOME" ]]; then
    warn "\$HOME ($HOME) is not writable — deploy.sh settings won't persist."
fi

# --- Fail closed: no off-loopback exposure without credentials --------------
is_loopback=0
case "$WEB_BIND" in
    127.0.0.1|::1|localhost) is_loopback=1 ;;
esac

if [[ $is_loopback -eq 0 && ( -z "$WEB_USER" || -z "$WEB_PASS" ) ]]; then
    die "WEB_BIND=$WEB_BIND exposes the terminal on the network but WEB_USER/WEB_PASS
    are not set. Refusing to start without basic auth. Either:
      * leave WEB_BIND unset (localhost only, reach it via: ssh -L $WEB_PORT:localhost:$WEB_PORT ...), or
      * set WEB_USER and WEB_PASS (and ideally WEB_TLS_CERT/WEB_TLS_KEY)."
fi

# --- Assemble ttyd arguments ------------------------------------------------
# -W : writable (interactive input — required)
# -m 1 : at most one client (avoid two browsers fighting over one TTY)
# -t titleFixed=... : browser tab title
ttyd_args=(-i "$WEB_BIND" -p "$WEB_PORT" -W -m 1 -t "titleFixed=P9 eKYC Deploy")

if [[ -n "$WEB_USER" && -n "$WEB_PASS" ]]; then
    ttyd_args+=(-c "$WEB_USER:$WEB_PASS")
    info "Basic auth ENABLED (user: $WEB_USER)."
else
    warn "Basic auth is OFF (loopback-only bind)."
fi

scheme="http"
if [[ -n "$WEB_TLS_CERT" || -n "$WEB_TLS_KEY" ]]; then
    [[ -n "$WEB_TLS_CERT" && -n "$WEB_TLS_KEY" ]] || die "Set BOTH WEB_TLS_CERT and WEB_TLS_KEY, or neither."
    [[ -f "$WEB_TLS_CERT" ]] || die "TLS cert not found: $WEB_TLS_CERT"
    [[ -f "$WEB_TLS_KEY"  ]] || die "TLS key not found: $WEB_TLS_KEY"
    ttyd_args+=(-S -C "$WEB_TLS_CERT" -K "$WEB_TLS_KEY")
    scheme="https"
    info "TLS ENABLED."
fi

# Full terminfo so deploy.sh's tput/clear/live-dashboard render correctly.
export TERM="${TERM:-xterm-256color}"

# --- Announce + launch ------------------------------------------------------
info "Serving $(basename "$WEB_TARGET") from $SCRIPT_DIR"
info "URL: ${scheme}://${WEB_BIND}:${WEB_PORT}"
if [[ $is_loopback -eq 1 ]]; then
    info "Loopback-only. From your machine, tunnel then open the URL above:"
    echo  "      ssh -L ${WEB_PORT}:localhost:${WEB_PORT} <user>@<this-host>"
fi
info "Selecting menu option 0 in the browser closes the session (no raw shell is exposed)."
info "Press Ctrl+C here to stop the server."
echo ""

# Serve deploy.sh directly (NOT an interactive shell): when the user picks menu
# 0 -> exit 0, the command ends and the browser session closes cleanly.
exec ttyd "${ttyd_args[@]}" bash "$WEB_TARGET"
