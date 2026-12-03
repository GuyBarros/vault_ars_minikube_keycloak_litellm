variable "datacenters" {
  type    = list(string)
  default = ["dc1"]
}

variable "vault_addr" {
  type    = string
  default = "http://vault.service.consul:8200"
}

variable "consul_http_addr" {
  type    = string
  default = "http://consul.service.consul:8500"
}

variable "ingress_domain" {
  type        = string
  description = "DNS suffix for Traefik routes, such as web.localhost."
  default     = "localhost"
}

variable "public_keycloak_url" {
  type    = string
  default = "http://keycloak.localhost"
}

variable "public_web_url" {
  type    = string
  default = "http://web.localhost"
}

variable "public_litellm_url" {
  type    = string
  default = "http://litellm.localhost"
}

variable "ollama_api_base" {
  type    = string
  default = "http://host.docker.internal:11434/v1"
}

variable "repo_root" {
  type        = string
  description = "Checkout used by file() when the job is submitted."
  default     = "."
}

variable "ai_agent_image" {
  type    = string
  default = "panchalravi/agentguard-ai-agent:latest"
}

variable "langchain_model" {
  type    = string
  default = "openai:qwen-local"
}

job "ai-agent" {
  datacenters = var.datacenters
  type        = "service"

  group "ai-agent" {
    network {
      mode = "bridge"
      port "http" {
        to = 8000
      }
    }

    service {
      name         = "ai-agent-ingress"
      port         = "http"
      address_mode = "host"
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.ai-agent.rule=Host(`ai-agent.${var.ingress_domain}`)",
        "traefik.http.routers.ai-agent.entrypoints=web",
        "traefik.http.routers.ai-agent.service=ai-agent-ingress",
      ]
    }

    service {
      name = "ai-agent"
      port = "http"
      meta {
        agent-tool-authz-role = "agent"
      }
      connect {
        sidecar_service {
          proxy {
            upstreams {
              destination_name = "token-exchange"
              local_bind_port  = 18081
            }
            upstreams {
              destination_name = "litellm-gateway"
              local_bind_port  = 14000
            }
          }
        }
      }
      check {
        type         = "http"
        address_mode = "host"
        path         = "/.well-known/agent-card.json"
        port         = "http"
        interval     = "10s"
        timeout      = "2s"
      }
    }

    task "ai-agent" {
      driver = "docker"

      identity {
        name = "vault_default"
        aud  = ["vault.io"]
        ttl  = "1h"
      }

      vault {
        role = "hashistack-ai-agent"
      }

      config {
        image = var.ai_agent_image
        ports = ["http"]
      }

      env {
        LANGCHAIN_MODEL                = var.langchain_model
        LITELLM_BASE_URL               = "http://127.0.0.1:14000/v1"
        OBO_ROLE_NAME                  = "agent-runtime"
        BYPASS_AUTH_TOKEN_EXCHANGE     = "false"
        HOST                           = "0.0.0.0"
        PORT                           = "8000"
        LOG_LEVEL                      = "INFO"
        USER_MCP_URL                   = "http://127.0.0.1:14000/user_mcp/mcp"
        ACTOR_TOKEN_PATH               = "${NOMAD_SECRETS_DIR}/actor-token"
        TOKEN_EXCHANGE_URL             = "http://127.0.0.1:18081/v1/identity/obo-token"
        TOKEN_EXCHANGE_TIMEOUT_SECONDS = "10"
        MCP_TOOL_CALL_TIMEOUT_SECONDS  = "120"
      }

      template {
        data        = <<EOH
{{ with secret "spiffe/role/ai-agent/mintjwt" "audience=agent-actor" }}{{ .Data.token }}{{ end }}
EOH
        destination = "secrets/actor-token"
        perms       = "644"
        change_mode = "noop"
      }

      resources {
        cpu    = 500
        memory = 512
      }
    }
  }
}
