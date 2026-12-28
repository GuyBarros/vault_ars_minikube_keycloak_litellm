#!/usr/bin/env bash
# App secrets (KV v2 mount hashistack/) and the OPA bundle + MCP catalog.
# Re-runs keep existing passwords and re-render the Keycloak realm from them.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GEN="${ROOT}/hashistack/generated"
mkdir -p "$GEN"

command -v vault >/dev/null
command -v jq >/dev/null
command -v openssl >/dev/null

enable_kv() {
  local mount="$1"
  vault secrets list -format=json | jq -e --arg p "${mount}/" 'has($p)' >/dev/null || \
    vault secrets enable -path="$mount" -version=2 kv
}

field_or_new() {
  local path="$1" field="$2"
  local existing
  existing="$(vault kv get -field="$field" "$path" 2>/dev/null || true)"
  if [[ -n "$existing" ]]; then
    printf '%s' "$existing"
  else
    openssl rand -hex 24
  fi
}

enable_kv hashistack
enable_kv opa-policies

if ! vault kv get hashistack/postgres >/dev/null 2>&1; then
  PG_USER="vault_user"
  PG_PASS="$(openssl rand -hex 24)"
  vault kv put hashistack/postgres username="$PG_USER" password="$PG_PASS"
else
  PG_USER="$(vault kv get -field=username hashistack/postgres)"
  PG_PASS="$(vault kv get -field=password hashistack/postgres)"
fi

KC_ADMIN="$(field_or_new hashistack/keycloak admin_password)"
PUBLIC_WEB_URL="${PUBLIC_WEB_URL:-http://web.localhost}"
PUBLIC_LITELLM_URL="${PUBLIC_LITELLM_URL:-http://litellm.localhost}"

WEB_SECRET="$(field_or_new hashistack/web client_secret)"
WEB_SESSION="$(field_or_new hashistack/web session_password)"
TX_SECRET="$(field_or_new hashistack/token-exchange obo_client_secret)"
LL_MASTER="$(field_or_new hashistack/litellm master_key)"
LL_SECRET="$(field_or_new hashistack/litellm client_secret)"
UM_SECRET="$(field_or_new hashistack/user-mcp client_secret)"

otp_or_new() {
  vault kv get -field="$1" hashistack/otp 2>/dev/null ||
    python3 -c 'import base64, os; print(base64.b32encode(os.urandom(20)).decode(), end="")'
}
OTP_USER="$(otp_or_new user)"
OTP_WRITER="$(otp_or_new writer)"
OTP_ADMIN="$(otp_or_new admin)"

# session cookie key must be at least 32 chars; hex 24 is 48.
sed -e "s/__WEB_CLIENT_SECRET__/${WEB_SECRET}/" \
  -e "s/__TOKEN_EXCHANGE_CLIENT_SECRET__/${TX_SECRET}/" \
  -e "s/__USER_MCP_CLIENT_SECRET__/${UM_SECRET}/" \
  -e "s/__LITELLM_CLIENT_SECRET__/${LL_SECRET}/" \
  -e "s/__OTP_SECRET_USER__/${OTP_USER}/" \
  -e "s/__OTP_SECRET_WRITER__/${OTP_WRITER}/" \
  -e "s/__OTP_SECRET_ADMIN__/${OTP_ADMIN}/" \
  -e "s#http://localhost:8080#${PUBLIC_WEB_URL}#g" \
  -e "s#http://localhost:4000#${PUBLIC_LITELLM_URL}#g" \
  "${ROOT}/infra/local-minikube/templates/keycloak-realm.json" > "${GEN}/keycloak-realm.json"

vault kv put hashistack/keycloak admin_password="$KC_ADMIN" realm=@"${GEN}/keycloak-realm.json"
vault kv put hashistack/web client_secret="$WEB_SECRET" session_password="$WEB_SESSION"
vault kv put hashistack/token-exchange obo_client_secret="$TX_SECRET"
vault kv put hashistack/litellm master_key="$LL_MASTER" client_secret="$LL_SECRET"
vault kv put hashistack/user-mcp client_secret="$UM_SECRET"
vault kv put hashistack/otp user="$OTP_USER" writer="$OTP_WRITER" admin="$OTP_ADMIN"

echo "=== OPA bundle ==="
vault kv put opa-policies/bundle \
  code_safety.rego=@"${ROOT}/infra/config/opa_policies/code_safety.rego" \
  patterns.rego=@"${ROOT}/infra/config/opa_policies/patterns.rego" \
  pii_filter.rego=@"${ROOT}/infra/config/opa_policies/pii_filter.rego" \
  prompt_injection.rego=@"${ROOT}/infra/config/opa_policies/prompt_injection.rego" \
  mcp_pep.rego=@"${ROOT}/infra/config/opa_policies/mcp_pep.rego"

if vault kv get opa-policies/mcp-authz/catalog >/dev/null 2>&1; then
  echo "opa-policies/mcp-authz/catalog already present; left in place"
else
  vault kv put opa-policies/mcp-authz/catalog - <<'EOF'
{"rules": {"default/litellm-gateway": {"default/user-mcp": {"allow": ["list_all_users", "search_users_by_first_name", "update_user_by_email", "create_user"]}}}}
EOF
fi

echo
echo "=== seeded ==="
echo "keycloak admin:     admin / ${KC_ADMIN}"
echo "postgres:           ${PG_USER} / (stored at hashistack/postgres)"
echo "realm file:         ${GEN}/keycloak-realm.json"
echo "demo logins:        user/user  writer/writer  admin/admin"
