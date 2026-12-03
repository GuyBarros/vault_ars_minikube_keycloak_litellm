#!/usr/bin/env bash
# Point Vault's database secrets engine at the Nomad Postgres service.
# Run after the postgres job is healthy and reachable from Vault.
set -euo pipefail

PG_HOST="${POSTGRES_HOST:-postgres.service.consul}"
PG_PORT="${POSTGRES_PORT:-5432}"
USERS_DB="${USERS_DB_NAME:-users}"

command -v vault >/dev/null
command -v jq >/dev/null

PG_USER="$(vault kv get -field=username hashistack/postgres)"
PG_PASS="$(vault kv get -field=password hashistack/postgres)"

vault secrets list -format=json | jq -e 'has("database/")' >/dev/null || \
  vault secrets enable -path=database database

vault write database/config/users-db \
  plugin_name=postgresql-database-plugin \
  allowed_roles="user-mcp-read-role,user-mcp-write-role" \
  connection_url="postgresql://{{username}}:{{password}}@${PG_HOST}:${PG_PORT}/${USERS_DB}?sslmode=disable" \
  username="$PG_USER" \
  password="$PG_PASS"

read_create=$(cat <<SQL
CREATE ROLE "{{name}}" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';
GRANT CONNECT ON DATABASE ${USERS_DB} TO "{{name}}";
GRANT USAGE ON SCHEMA public TO "{{name}}";
GRANT SELECT ON users TO "{{name}}";
SQL
)
write_create=$(cat <<SQL
CREATE ROLE "{{name}}" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';
GRANT CONNECT ON DATABASE ${USERS_DB} TO "{{name}}";
GRANT USAGE ON SCHEMA public TO "{{name}}";
GRANT SELECT, INSERT, UPDATE ON users TO "{{name}}";
GRANT USAGE, SELECT ON SEQUENCE users_id_seq TO "{{name}}";
SQL
)
db_revoke=$(cat <<SQL
REVOKE ALL PRIVILEGES ON users FROM "{{name}}";
REVOKE ALL PRIVILEGES ON SEQUENCE users_id_seq FROM "{{name}}";
REVOKE ALL PRIVILEGES ON SCHEMA public FROM "{{name}}";
REVOKE CONNECT ON DATABASE ${USERS_DB} FROM "{{name}}";
DROP ROLE IF EXISTS "{{name}}";
SQL
)

jq -n --arg db "users-db" --arg create "$read_create" --arg revoke "$db_revoke" \
  '{db_name: $db, default_ttl: 3600, max_ttl: 86400, creation_statements: [$create], revocation_statements: [$revoke]}' \
  | vault write database/roles/user-mcp-read-role -

jq -n --arg db "users-db" --arg create "$write_create" --arg revoke "$db_revoke" \
  '{db_name: $db, default_ttl: 3600, max_ttl: 86400, creation_statements: [$create], revocation_statements: [$revoke]}' \
  | vault write database/roles/user-mcp-write-role -

echo "database/config/users-db -> ${PG_HOST}:${PG_PORT}/${USERS_DB}"
