Kind = "service-intentions"
Name = "opa-service"
Sources = [
  { Name = "ai-agent", Action = "allow" },
  { Name = "opa-gov-api", Action = "allow" },
  { Name = "litellm-gateway", Action = "allow" },
]
