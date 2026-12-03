Kind = "service-intentions"
Name = "keycloak"
Sources = [
  { Name = "token-exchange", Action = "allow" },
  { Name = "user-mcp", Action = "allow" },
  { Name = "litellm-gateway", Action = "allow" },
  { Name = "web", Action = "allow" },
]
