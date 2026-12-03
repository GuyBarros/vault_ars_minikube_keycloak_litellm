#!/usr/bin/env bash
# Keycloak-facing Vault config: jwt-keycloak, Transform, and the OAuth
# resource server. Same control plane as infra/local-minikube/keycloak.sh,
# with issuer/JWKS aimed at the Nomad publish ports.
#
# Run after Keycloak is healthy. Vault must be able to fetch KEYCLOAK_JWKS_URL.
# The issuer stays the browser-facing URL stamped into tokens.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GEN="${ROOT}/hashistack/generated"
mkdir -p "$GEN"

KEYCLOAK_ISSUER="${KEYCLOAK_ISSUER:-http://keycloak.localhost/realms/demo}"
KEYCLOAK_JWKS_URL="${KEYCLOAK_JWKS_URL:-http://keycloak.service.consul:8081/realms/demo/protocol/openid-connect/certs}"

command -v vault >/dev/null
command -v jq >/dev/null

if [[ ! -f "${GEN}/keycloak-realm.json" ]]; then
  vault kv get -field=realm hashistack/keycloak > "${GEN}/keycloak-realm.json"
fi

vault auth list -format=json | jq -e 'has("jwt-keycloak/")' >/dev/null || \
  vault auth enable -path=jwt-keycloak -description="Keycloak OBO tokens for user-mcp" jwt
vault write auth/jwt-keycloak/config \
  jwks_url="$KEYCLOAK_JWKS_URL" \
  bound_issuer="$KEYCLOAK_ISSUER" \
  jwt_supported_algs="RS256"

jq -n '{role_type: "jwt", user_claim: "preferred_username", bound_audiences: ["user-mcp"], bound_claims_type: "glob", bound_claims: {groups: ["reader", "writer", "admin"], scope: "*users.read*"}, token_ttl: 300, token_max_ttl: 900, token_type: "service"}' \
  | vault write auth/jwt-keycloak/role/user-mcp-oidc-read -
jq -n '{role_type: "jwt", user_claim: "preferred_username", bound_audiences: ["user-mcp"], bound_claims_type: "glob", bound_claims: {groups: ["writer", "admin"], scope: "*users.write*", acr: "2"}, token_ttl: 300, token_max_ttl: 900, token_type: "service"}' \
  | vault write auth/jwt-keycloak/role/user-mcp-oidc-write -

vault secrets list -format=json | jq -e 'has("totp/")' >/dev/null || vault secrets enable totp
for user in user writer admin; do
  otp_secret="$(jq -r --arg u "$user" '.users[] | select(.username == $u) | .credentials[] | select(.type == "otp") | .secretData | fromjson | .value' "${GEN}/keycloak-realm.json")"
  vault write "totp/keys/${user}" key="$otp_secret" issuer=Keycloak account_name="$user" \
    algorithm=SHA1 digits=6 period=30 generate=false
done

vault secrets list -format=json | jq -e 'has("transform/")' >/dev/null || \
  vault secrets enable transform
vault write transform/template/user-mcp-ssn type=regex pattern='(\d{3})-(\d{2})-(\d{4})'
vault write transform/transformation/user-mcp-ssn type=masking masking_character='*' template=user-mcp-ssn allowed_roles=user-mcp-transform
vault write transform/template/user-mcp-credit-card type=regex pattern='(\d{4})-(\d{4})-(\d{4})-(\d{4})'
vault write transform/transformation/user-mcp-credit-card type=masking masking_character='*' template=user-mcp-credit-card allowed_roles=user-mcp-transform
vault write transform/template/user-mcp-phone type=regex pattern='\+1-(\d{3})-(\d{3})-(\d{4})'
vault write transform/transformation/user-mcp-phone type=masking masking_character='*' template=user-mcp-phone allowed_roles=user-mcp-transform
vault write transform/template/user-mcp-ip-address type=regex pattern='(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})'
vault write transform/transformation/user-mcp-ip-address type=masking masking_character='*' template=user-mcp-ip-address allowed_roles=user-mcp-transform
vault write transform/role/user-mcp-transform \
  transformations=user-mcp-ssn,user-mcp-credit-card,user-mcp-phone,user-mcp-ip-address

vault policy write user-mcp-agentic-read - <<'EOT'
path "database/creds/user-mcp-read-role" {
  capabilities = ["read"]
}
path "transform/encode/user-mcp-transform" {
  capabilities = ["create", "update"]
}
path "sys/leases/revoke" {
  capabilities = ["update"]
}
EOT

vault policy write user-mcp-agentic-write - <<'EOT'
path "database/creds/user-mcp-write-role" {
  capabilities = ["read"]
}
path "transform/encode/user-mcp-transform" {
  capabilities = ["create", "update"]
}
path "sys/leases/revoke" {
  capabilities = ["update"]
}
EOT

register_user_entity() {
  local username="$1" policies="$2"
  vault write identity/entity name="user-${username}" policies="$policies" >/dev/null 2>&1 || true
  local entity_id
  entity_id="$(vault read -field=id "identity/entity/name/user-${username}")"
  vault write identity/entity-alias \
    name="$username" \
    canonical_id="$entity_id" \
    issuer="$KEYCLOAK_ISSUER" \
    external_id="$username" \
    >/dev/null 2>&1 || true
}
register_user_entity "user" "user-mcp-agentic-read"
register_user_entity "writer" "user-mcp-agentic-read,user-mcp-agentic-write"
register_user_entity "admin" "user-mcp-agentic-read,user-mcp-agentic-write"

vault write identity/entity name=ai-agent-agentic \
  policies="user-mcp-agentic-read,user-mcp-agentic-write" >/dev/null 2>&1 || true
AI_AGENT_ENTITY_ID="$(vault read -field=id identity/entity/name/ai-agent-agentic)"
vault write identity/entity-alias \
  name="ai-agent" \
  canonical_id="$AI_AGENT_ENTITY_ID" \
  issuer="$KEYCLOAK_ISSUER" \
  external_id="ai-agent" \
  >/dev/null 2>&1 || true

if vault read sys/activation-flags >/dev/null 2>&1 && vault read sys/activation-flags | grep -q "oauth-resource-server"; then
  vault read sys/activation-flags | grep "^activated" | grep -q "oauth-resource-server" \
    || vault write -f sys/activation-flags/oauth-resource-server/activate || true
fi
if ! vault write sys/config/oauth-resource-server/keycloak-demo \
  issuer_id="$KEYCLOAK_ISSUER" \
  use_jwks=true \
  jwks_uri="$KEYCLOAK_JWKS_URL" \
  user_claim="sub" \
  jwt_type="access_token" \
  audiences="user-mcp" \
  optional_authorization_details=false; then
  echo "oauth resource server was not configured; continuing" >&2
fi

if ! vault write agent-registry/register display_name="ai-agent" entity_id="$AI_AGENT_ENTITY_ID" \
  owner=admin \
  description="ai-iam-guardrails demo agent" \
  ceiling_policies=user-mcp-agentic-read \
  ceiling_policies=user-mcp-agentic-write; then
  echo "agent-registry was not configured; continuing" >&2
fi

echo "jwt-keycloak issuer: ${KEYCLOAK_ISSUER}"
echo "jwt-keycloak jwks:   ${KEYCLOAK_JWKS_URL}"
echo "step-up OTP:         vault read totp/code/<user|writer|admin>"
