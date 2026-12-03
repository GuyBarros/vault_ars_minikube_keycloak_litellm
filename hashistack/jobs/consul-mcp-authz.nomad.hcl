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

variable "consul_mcp_authz_image" {
  type    = string
  default = "panchalravi/consul-mcp-authz:latest"
}

variable "consul_mcp_authz_port" {
  type    = number
  default = 8502
}

# When true, render the Consul ACL token from opa-policies/consul/mcp-authz-token
# so catalog discovery is enabled. Leave false until that KV exists.
variable "consul_discovery" {
  type    = bool
  default = false
}

job "consul-mcp-authz" {
  datacenters = var.datacenters
  type        = "service"

  group "consul-mcp-authz" {
    network {
      mode = "bridge"
      port "api" {
        to = 8080
      }
      port "ui" {
        static = var.consul_mcp_authz_port
        to     = 8502
      }
    }

    service {
      name         = "authz-ui-ingress"
      port         = "ui"
      address_mode = "host"
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.authz.rule=Host(`authz.${var.ingress_domain}`)",
        "traefik.http.routers.authz.entrypoints=web",
        "traefik.http.routers.authz.service=authz-ui-ingress",
      ]
    }

    service {
      name         = "authz-api-ingress"
      port         = "api"
      address_mode = "host"
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.authz-api.rule=Host(`authz-api.${var.ingress_domain}`)",
        "traefik.http.routers.authz-api.entrypoints=web",
        "traefik.http.routers.authz-api.service=authz-api-ingress",
      ]
    }

    service {
      name = "consul-mcp-authz"
      port = "api"
      connect {
        sidecar_service {
          proxy {
            upstreams {
              destination_name = "user-mcp"
              local_bind_port  = 18090
            }
          }
        }
      }
      check {
        type         = "http"
        address_mode = "host"
        path         = "/healthz"
        port         = "api"
        interval     = "10s"
        timeout      = "2s"
      }
    }

    task "consul-mcp-authz" {
      driver = "docker"

      identity {
        name = "vault_default"
        aud  = ["vault.io"]
        ttl  = "1h"
      }

      vault {
        role = "hashistack-consul-mcp-authz"
      }

      config {
        image = var.consul_mcp_authz_image
        ports = ["api", "ui"]
      }

      env {
        MCP_AUTHZ_API_VAULT_ADDR        = var.vault_addr
        MCP_AUTHZ_API_VAULT_TLS_VERIFY  = "false"
        MCP_AUTHZ_API_VAULT_TOKEN_PATH  = "${NOMAD_SECRETS_DIR}/vault-token"
        MCP_AUTHZ_API_VAULT_KV_MOUNT    = "opa-policies"
        MCP_AUTHZ_API_VAULT_KV_PATH     = "mcp-authz/catalog"
        MCP_AUTHZ_API_CONSUL_ADDR       = var.consul_http_addr
        MCP_AUTHZ_API_CONSUL_TLS_VERIFY = "false"
        MCP_AUTHZ_API_CONSUL_TOKEN_PATH = "${NOMAD_SECRETS_DIR}/consul-token"
        MCP_AUTHZ_API_LOG_LEVEL         = "INFO"
      }

      template {
        data        = <<EOH
{{ with env "VAULT_TOKEN" }}{{ . }}{{ end }}
EOH
        destination = "secrets/vault-token"
        perms       = "644"
        change_mode = "noop"
      }

      dynamic "template" {
        for_each = var.consul_discovery ? [1] : []
        content {
          data        = <<EOH
{{ with secret "opa-policies/data/consul/mcp-authz-token" }}{{ .Data.data.token }}{{ end }}
EOH
          destination = "secrets/consul-token"
          perms       = "644"
          change_mode = "noop"
        }
      }

      resources {
        cpu    = 300
        memory = 512
      }
    }
  }
}
