#!/usr/bin/env bash
# Vault auth for Nomad workload identity, plus the SPIFFE / OIDC roles the
# jobs template. Does not install Vault. Requires VAULT_ADDR and VAULT_TOKEN.
#
# Nomad servers must already trust this mount:
#   vault {
#     enabled               = true
#     address               = "<VAULT_ADDR>"
#     jwt_auth_backend_path = "jwt-nomad"
#     default_identity {
#       aud = ["vault.io"]
#       ttl = "1h"
#     }
#   }
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
JWT_PATH="${JWT_AUTH_PATH:-jwt-nomad}"
NOMAD_JWKS_URL="${NOMAD_JWKS_URL:-http://nomad.service.consul:4646/.well-known/jwks.json}"
SPIFFE_TRUST_DOMAIN="${SPIFFE_TRUST_DOMAIN:-agentic.demo}"
ID_ORG="${ID_ORG:-ibm}"
ID_BU="${ID_BU:-hr}"
ID_DEPT="${ID_DEPT:-payroll}"
ID_SVC_GROUP="${ID_SVC_GROUP:-employee-profile}"

command -v vault >/dev/null
command -v jq >/dev/null

echo "=== policies ==="
for policy in postgres keycloak web token-exchange litellm ai-agent opa opa-mcp-authz consul-mcp-authz; do
  vault policy write "hashistack-${policy}" "${ROOT}/hashistack/vault/policies/${policy}.hcl"
done

echo "=== jwt auth ${JWT_PATH} (Nomad workload identity) ==="
if ! vault auth list -format=json | jq -e --arg p "${JWT_PATH}/" 'has($p)' >/dev/null; then
  vault auth enable -path="$JWT_PATH" -description="Nomad workload identity" jwt
fi
vault write "auth/${JWT_PATH}/config" jwks_url="$NOMAD_JWKS_URL"

# job name -> policy (role name is hashistack-<policy file stem>, except where
# the Nomad job name differs from the policy file).
write_role() {
  local role="$1" job="$2" policy="$3"
  jq -n --arg job "$job" --arg policy "$policy" '{
    role_type: "jwt",
    bound_audiences: ["vault.io"],
    bound_claims_type: "string",
    bound_claims: {nomad_namespace: "default", nomad_job_id: $job},
    user_claim: "nomad_job_id",
    token_policies: [$policy],
    token_period: 1800,
    token_type: "service",
    token_explicit_max_ttl: 0
  }' | vault write "auth/${JWT_PATH}/role/${role}" -
}

write_role hashistack-postgres postgres hashistack-postgres
write_role hashistack-keycloak keycloak hashistack-keycloak
write_role hashistack-web web hashistack-web
write_role hashistack-token-exchange token-exchange hashistack-token-exchange
write_role hashistack-litellm litellm-gateway hashistack-litellm
write_role hashistack-ai-agent ai-agent hashistack-ai-agent
write_role hashistack-opa opa hashistack-opa
write_role hashistack-opa-mcp-authz opa-mcp-authz hashistack-opa-mcp-authz
write_role hashistack-consul-mcp-authz consul-mcp-authz hashistack-consul-mcp-authz

echo "=== identity OIDC role agent-role (LiteLLM actor token) ==="
vault read identity/oidc/key/default >/dev/null 2>&1 || \
  vault write identity/oidc/key/default rotation_period="730h" verification_ttl="24h" algorithm="RS256"
if ! vault read identity/oidc/role/agent-role >/dev/null 2>&1; then
  issuer="${VAULT_ADDR:?VAULT_ADDR is required}"
  vault write identity/oidc/config issuer="$issuer"
  template=$(jq -n -r --arg org "$ID_ORG" --arg bu "$ID_BU" --arg dept "$ID_DEPT" --arg svc "$ID_SVC_GROUP" \
    '"{\"org\": \"" + $org + "\", \"bu\": \"" + $bu + "\", \"department\": \"" + $dept + "\", \"service_group\": \"" + $svc + "\", \"entity_id\": {{identity.entity.id}}, \"agent_id\": \"ai-agent\"}"')
  jq -n --arg key "default" --argjson ttl 3600 --arg template "$template" \
    '{key: $key, ttl: $ttl, template: $template, client_id: "agent-actor"}' | vault write identity/oidc/role/agent-role -
else
  echo "identity/oidc/role/agent-role already exists; left in place"
fi

echo "=== SPIFFE secrets engine (ai-agent JWT-SVID) ==="
spiffe_just_enabled=false
if vault secrets list -format=json | jq -e 'has("spiffe/")' >/dev/null; then
  echo "spiffe/ already enabled"
else
  vault secrets enable -path=spiffe spiffe
  spiffe_just_enabled=true
fi
if [[ "$spiffe_just_enabled" == true ]]; then
  vault write spiffe/config \
    trust_domain="$SPIFFE_TRUST_DOMAIN" \
    jwt_issuer_url="${VAULT_ADDR:?}/v1/spiffe"
fi
if [[ "${REWRITE_SPIFFE:-0}" == 1 ]] || ! vault read spiffe/role/ai-agent >/dev/null 2>&1; then
  spiffe_template=$(jq -n -c \
    --arg sub "spiffe://${SPIFFE_TRUST_DOMAIN}/ns/default/sa/ai-agent" \
    --arg org "$ID_ORG" --arg bu "$ID_BU" --arg dept "$ID_DEPT" --arg svc "$ID_SVC_GROUP" \
    '{sub: $sub, org: $org, bu: $bu, department: $dept, service_group: $svc, agent_id: "ai-agent"}')
  vault write spiffe/role/ai-agent template="$spiffe_template" ttl=1h use_jti_claim=true
else
  echo "spiffe/role/ai-agent already exists; left in place (set REWRITE_SPIFFE=1 to replace it)"
fi
if vault read spiffe/config >/dev/null 2>&1; then
  echo "SPIFFE jwt issuer (token-exchange IDENTITY_BROKER_ACTOR_ISSUER must match):"
  vault read -field=jwt_issuer_url spiffe/config
  echo
fi

echo "Nomad jwt_auth_backend_path must be ${JWT_PATH}."
echo "JWKS URL written for Vault to fetch: ${NOMAD_JWKS_URL}"
