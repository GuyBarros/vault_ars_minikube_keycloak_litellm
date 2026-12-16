#!/bin/bash
# Vault login with Keycloak SSO: a `vault` client in the demo realm, an `oidc`
# auth mount, and a Keycloak-group -> Vault-policy mapping.
# Idempotent. Run after keycloak.sh.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GEN_DIR="$SCRIPT_DIR/generated"
KEYCLOAK="http://localhost:8081"

export VAULT_ADDR="https://localhost:8200"
export VAULT_SKIP_VERIFY=true
export VAULT_TOKEN
VAULT_TOKEN=$(cat "$GEN_DIR/vault_token")

SECRET_FILE="$GEN_DIR/keycloak_client_secret_vault"
[ -f "$SECRET_FILE" ] || openssl rand -hex 24 > "$SECRET_FILE"
CLIENT_SECRET=$(cat "$SECRET_FILE")

# The UI's and the CLI's (`vault login -method=oidc`) callback URLs.
REDIRECT_URIS='["https://localhost:8200/ui/vault/auth/oidc/oidc/callback","http://localhost:8250/oidc/callback"]'

echo "=== Keycloak client 'vault' ==="
# Via the admin API, not the realm template: Keycloak only imports the template
# when the realm doesn't exist yet.
kc_token=$(curl -sSf "$KEYCLOAK/realms/master/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=admin-cli -d username=admin \
  --data-urlencode "password@"<(tr -d '\n' < "$GEN_DIR/keycloak_admin_password") | jq -r .access_token)
KC_API() { curl -sSf -H "Authorization: Bearer $kc_token" -H "Content-Type: application/json" "$@"; }

client=$(jq -n --arg secret "$CLIENT_SECRET" --argjson uris "$REDIRECT_URIS" '{
  clientId: "vault", description: "Vault UI/CLI login (OIDC authorization-code SSO)",
  protocol: "openid-connect", publicClient: false, secret: $secret,
  standardFlowEnabled: true, directAccessGrantsEnabled: false, fullScopeAllowed: false,
  redirectUris: $uris,
  attributes: {"pkce.code.challenge.method": "S256"},
  protocolMappers: [
    {name: "groups", protocol: "openid-connect", protocolMapper: "oidc-group-membership-mapper",
     config: {"claim.name": "groups", "full.path": "false", "id.token.claim": "true"}},
    {name: "preferred_username", protocol: "openid-connect", protocolMapper: "oidc-usermodel-property-mapper",
     config: {"user.attribute": "username", "claim.name": "preferred_username", "jsonType.label": "String", "id.token.claim": "true"}}
  ]}')
client_id=$(KC_API "$KEYCLOAK/admin/realms/demo/clients?clientId=vault" | jq -r '.[0].id // empty')
if [ -z "$client_id" ]; then
  KC_API -X POST "$KEYCLOAK/admin/realms/demo/clients" -d @- <<<"$client"
else
  # Mappers are only set at creation; this endpoint ignores them on update.
  KC_API -X PUT "$KEYCLOAK/admin/realms/demo/clients/$client_id" -d @- <<<"$client"
fi

echo "=== Vault oidc auth mount ==="
vault auth list -format=json | jq -e 'has("oidc/")' >/dev/null || \
  vault auth enable -path=oidc -description="Human SSO login through Keycloak" oidc
vault auth tune -listing-visibility=unauth oidc/

# Vault fetches the discovery document while handling this write, so it fails
# until the mesh route to Keycloak (see vault-server-values.yaml.tftpl) is up.
configured=""
for i in $(seq 1 20); do
  if err=$(vault write auth/oidc/config \
    oidc_discovery_url="$KEYCLOAK/realms/demo" \
    oidc_client_id=vault \
    oidc_client_secret="$CLIENT_SECRET" \
    default_role=keycloak 2>&1); then configured=1; break; fi
  sleep 3
done
[ -n "$configured" ] || {
  echo "$err" >&2
  echo "Vault can't reach Keycloak at $KEYCLOAK. If vault-0 predates its keycloak upstream annotation," >&2
  echo "delete the pod (kubectl -n vault delete pod vault-0) and re-run 'make bootstrap' to unseal it." >&2
  exit 1
}

jq -n --argjson uris "$REDIRECT_URIS" '{role_type: "oidc", user_claim: "preferred_username",
  groups_claim: "groups", allowed_redirect_uris: $uris, token_policies: ["default"],
  token_ttl: "1h", token_max_ttl: "8h"}' \
  | vault write auth/oidc/role/keycloak -

echo "=== Keycloak groups -> Vault policies ==="
# "*" in the root namespace also matches child namespaces, so reader and writer
# need an explicit deny per child. Re-run this script after adding a namespace.
deny_child_namespaces=$(vault namespace list -format=json 2>/dev/null | jq -r '.[] | "path \"\(.)*\" { capabilities = [\"deny\"] }"' || true)

# Root-like, child namespaces included.
vault policy write vault-admin - <<-EOT
	path "*" {
	  capabilities = ["create", "read", "update", "patch", "delete", "list", "sudo"]
	}
	EOT

# Read/write on every secrets engine. Read-only where a write would let a writer
# grant themselves more access (policies, auth methods, group membership).
vault policy write vault-writer - <<-EOT
	path "*" {
	  capabilities = ["create", "read", "update", "patch", "delete", "list"]
	}
	path "sys/*" {
	  capabilities = ["read", "list"]
	}
	path "auth/*" {
	  capabilities = ["read", "list"]
	}
	path "identity/*" {
	  capabilities = ["read", "list"]
	}
	path "agent-registry/*" {
	  capabilities = ["read", "list"]
	}
	$deny_child_namespaces
	EOT

# Read-only. The denied paths are reads that hand out more than read access:
# a writable database login, other users' OTP codes, and agent identity tokens.
vault policy write vault-reader - <<-EOT
	path "*" {
	  capabilities = ["read", "list"]
	}
	path "database/creds/user-mcp-write-role" {
	  capabilities = ["deny"]
	}
	path "totp/code/*" {
	  capabilities = ["deny"]
	}
	path "identity/oidc/token/*" {
	  capabilities = ["deny"]
	}
	$deny_child_namespaces
	EOT

accessor=$(vault auth list -format=json | jq -r '."oidc/".accessor')
for group in admin writer reader; do
  vault write identity/group name="keycloak-$group" type=external policies="vault-$group" >/dev/null
  info=$(vault read -format=json "identity/group/name/keycloak-$group")
  if [ "$(jq -r '.data.alias.name // empty' <<<"$info")" != "$group" ]; then
    vault write identity/group-alias name="$group" mount_accessor="$accessor" \
      canonical_id="$(jq -r .data.id <<<"$info")" >/dev/null
  fi
done

echo
echo "Vault SSO ready: https://localhost:8200 (method OIDC), or"
echo "  VAULT_ADDR=https://localhost:8200 VAULT_SKIP_VERIFY=true vault login -method=oidc"
