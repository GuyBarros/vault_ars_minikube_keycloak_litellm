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

variable "user_mcp_image" {
  type    = string
  default = "panchalravi/agentguard-user-mcp:latest"
}

job "user-mcp" {
  datacenters = var.datacenters
  type        = "service"

  group "user-mcp" {
    network {
      mode = "bridge"
      port "http" {
        to = 8090
      }
    }

    service {
      name         = "user-mcp-ingress"
      port         = "http"
      address_mode = "host"
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.user-mcp.rule=Host(`user-mcp.${var.ingress_domain}`)",
        "traefik.http.routers.user-mcp.entrypoints=web",
        "traefik.http.routers.user-mcp.service=user-mcp-ingress",
      ]
    }

    service {
      name = "user-mcp"
      port = "http"
      meta {
        agent-tool-authz-role = "mcp-server"
      }
      connect {
        sidecar_service {
          proxy {
            upstreams {
              destination_name = "postgres"
              local_bind_port  = 15432
            }
            upstreams {
              destination_name = "keycloak"
              local_bind_port  = 18080
            }
          }
        }
      }
    }

    task "user-mcp" {
      driver = "docker"

      config {
        image = var.user_mcp_image
        ports = ["http"]
      }

      env {
        USER_MCP_PG_URL                 = "postgresql://127.0.0.1:15432/users?sslmode=disable"
        USER_BACKEND                    = "postgres"
        USER_MCP_DB_AUTH_MODE           = "vault"
        USER_MCP_AUTO_MIGRATE           = "true"
        USER_MCP_HOST                   = "0.0.0.0"
        USER_MCP_PORT                   = "8090"
        USER_MCP_PATH                   = "/mcp"
        USER_MCP_LOG_LEVEL              = "INFO"
        USER_MCP_KEYCLOAK_BASE_URL      = "http://127.0.0.1:18080/realms/demo"
        USER_MCP_KEYCLOAK_JWKS_URL      = "http://127.0.0.1:18080/realms/demo/protocol/openid-connect/certs"
        USER_MCP_AUDIENCE               = "user-mcp"
        USER_MCP_ISSUER                 = "${var.public_keycloak_url}/realms/demo"
        USER_MCP_JWKS_CACHE_SECONDS     = "3600"
        USER_MCP_BYPASS_AUTH            = "false"
        USER_MCP_ALLOW_UNAUTH_DISCOVERY = "true"
        USER_MCP_PEP_MODE               = "runtime"
        USER_MCP_VAULT_ADDR             = var.vault_addr
        USER_MCP_VAULT_NAMESPACE        = "root"
        USER_MCP_VAULT_VERIFY_TLS       = "false"
        USER_MCP_VAULT_TIMEOUT_SECONDS  = "10"
        USER_MCP_VAULT_JWT_PATH         = "jwt-keycloak"
        USER_MCP_VAULT_JWT_READ_ROLE    = "user-mcp-oidc-read"
        USER_MCP_VAULT_JWT_WRITE_ROLE   = "user-mcp-oidc-write"
        USER_MCP_VAULT_DB_READ_PATH     = "database/creds/user-mcp-read-role"
        USER_MCP_VAULT_DB_WRITE_PATH    = "database/creds/user-mcp-write-role"
      }

      resources {
        cpu    = 300
        memory = 512
      }
    }
  }
}
