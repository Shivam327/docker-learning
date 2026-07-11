#!/bin/sh
set -ex

echo "Waiting for Vault..."

until vault status >/dev/null 2>&1; do
  sleep 2
done


echo "Vault is ready"


export VAULT_ADDR=http://vault:8200
export VAULT_TOKEN=root


# Enable KV v2 if not already enabled

vault secrets list | grep -q "^secret/" || \
vault secrets enable -path=secret kv-v2


echo "Writing backend secrets..."


vault kv put secret/backend \
  DB_USER=demo_user \
  DB_PASSWORD=super_secret_demo_password \
  DB_NAME=demo_db \
  DB_PORT=5432 \
  S3_ACCESS_KEY=admin_user \
  S3_SECRET_KEY=super_secret_key \
  S3_BUCKET=uploads


echo "Vault initialization completed"