#!/bin/sh
# ============================================================================
# Vault first-pass initializer (DEV mode) — DATA-DRIVEN from .env.
#
# Organise .env with section markers (plain comments, ignored by docker compose):
#     # vault: common          <- keys shared by BOTH backends
#     DB_USERNAME=...
#     # vault: client          <- client backend only
#     RAZORPAY_API_KEY=...
#     # vault: admin           <- admin backend only
#     BACKOFFICE_PASSWORD=...
# Every KEY=VALUE under a marker is written to secret/<section>. Keys BEFORE the
# first marker default to secret/common. Add a new secret = drop it under the
# right header; no change to this script. Reseeds each `up` (-dev is in-memory).
#
# Values are sent as JSON on stdin (vault kv put ... -) so they're stored
# LITERALLY — no problems with values that start with '@' (Vault would otherwise
# treat @foo as "read from file foo"), '-', or contain '$', '=', spaces, etc.
#
# Requires .env mounted at /init.env (see docker-compose vault-init).
# ============================================================================
set -e

export VAULT_ADDR="${VAULT_ADDR:-http://vault:8200}"
export VAULT_TOKEN="${VAULT_TOKEN:-root}"
ENVFILE="${ENVFILE:-/init.env}"

echo "Waiting for Vault at $VAULT_ADDR ..."
until vault status >/dev/null 2>&1; do sleep 2; done
echo "Vault is ready."

vault secrets list | grep -q "^secret/" || vault secrets enable -path=secret kv-v2

[ -f "$ENVFILE" ] || { echo "ERROR: $ENVFILE not found (mount ./.env into vault-init)."; exit 1; }

# JSON-escape a string: backslash first, then double-quote.
json_esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

section="common"     # keys before any marker land here
pairs=""             # accumulated JSON  "k":"v","k2":"v2"
cnt=0

flush_section() {    # writes the current section (globals: section, pairs, cnt)
    [ -n "$pairs" ] || return 0
    # Write the JSON to a temp file and load with @file — the documented,
    # build-independent way (more reliable than piping JSON on stdin).
    tmp=$(mktemp 2>/dev/null || echo "/tmp/vault_seed_$$_$section.json")
    printf '{%s}' "$pairs" > "$tmp"
    echo "  secret/$section  <- $cnt key(s)"
    vault kv put "secret/$section" "@$tmp" >/dev/null
    rm -f "$tmp"
    pairs=""; cnt=0
}

while IFS= read -r line || [ -n "$line" ]; do
    line=$(printf '%s' "$line" | tr -d '\r')          # tolerate CRLF

    # Section marker?  (# vault: common|client|admin — case-insensitive)
    low=$(printf '%s' "$line" | tr 'A-Z' 'a-z')
    new=""
    case "$low" in
        \#*vault*common*) new="common" ;;
        \#*vault*client*) new="client" ;;
        \#*vault*admin*)  new="admin"  ;;
    esac
    if [ -n "$new" ]; then flush_section; section="$new"; continue; fi

    case "$line" in ""|\#*) continue ;; esac           # blank / comment
    case "$line" in *=*) : ;; *) continue ;; esac      # must be KEY=VALUE
    key=$(printf '%s' "${line%%=*}" | tr -d ' ')
    # Vault/.env keys here are [A-Za-z0-9_]. WARN (don't silently drop) on anything
    # else, so a mistyped key never quietly goes missing from Vault.
    case "$key" in
        ''|*[!A-Za-z0-9_]*) echo "  WARN: skipping key with unsupported chars: '$key'"; continue ;;
    esac
    val="${line#*=}"
    case "$val" in                                     # strip one layer of quotes
        \"*\") val="${val#\"}"; val="${val%\"}" ;;
        \'*\') val="${val#\'}"; val="${val%\'}" ;;
    esac

    ek=$(json_esc "$key"); ev=$(json_esc "$val")
    if [ -z "$pairs" ]; then pairs="\"$ek\":\"$ev\""; else pairs="$pairs,\"$ek\":\"$ev\""; fi
    cnt=$((cnt + 1))
done < "$ENVFILE"
flush_section

echo "Vault initialization completed."
echo "Verify: docker exec p9ekyc-vault vault kv get secret/common"
