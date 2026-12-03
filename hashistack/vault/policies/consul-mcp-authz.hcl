path "opa-policies/data/mcp-authz/catalog" {
  capabilities = ["create", "read", "update"]
}

path "opa-policies/metadata/mcp-authz/catalog" {
  capabilities = ["read"]
}

path "opa-policies/data/consul/mcp-authz-token" {
  capabilities = ["read"]
}
