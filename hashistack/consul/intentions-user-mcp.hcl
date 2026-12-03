Kind = "service-intentions"
Name = "user-mcp"
Sources = [
  { Name = "litellm-gateway", Action = "allow" },
  { Name = "consul-mcp-authz", Action = "allow" },
]
