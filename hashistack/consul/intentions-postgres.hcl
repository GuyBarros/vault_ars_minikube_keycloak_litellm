Kind = "service-intentions"
Name = "postgres"
Sources = [
  { Name = "keycloak", Action = "allow" },
  { Name = "user-mcp", Action = "allow" },
  { Name = "litellm-gateway", Action = "allow" },
]
