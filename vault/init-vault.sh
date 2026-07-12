#!/bin/sh
set -ex

echo "Waiting for Vault..."

until vault status >/dev/null 2>&1; do
  sleep 2
done

echo "Vault is ready"

export VAULT_ADDR="${VAULT_ADDR}"
export VAULT_TOKEN="${VAULT_TOKEN}"

# Enable KV v2 if not already enabled
vault secrets list | grep -q "^secret/" || \
vault secrets enable -path=secret kv-v2

echo "Writing backend secrets..."

vault kv put secret/backend \
  DB_USER="$DB_USER" \
  DB_PASSWORD="$DB_PASSWORD" \
  DB_NAME="$DB_NAME" \
  DB_PORT="$DB_PORT" \
  S3_ACCESS_KEY="$S3_ACCESS_KEY" \
  S3_SECRET_KEY="$S3_SECRET_KEY" \
  S3_BUCKET="$S3_BUCKET"

echo "Vault initialization completed"