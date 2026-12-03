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

variable "token_exchange_image" {
  type    = string
  default = "panchalravi/agentguard-token-exchange:latest"
}

# SPIFFE jwt_issuer_url. Empty uses <vault_addr>/v1/spiffe.
variable "actor_issuer" {
  type    = string
  default = ""
}

locals {
  actor_issuer = var.actor_issuer != "" ? var.actor_issuer : "${trimsuffix(var.vault_addr, "/")}/v1/spiffe"
}

job "token-exchange" {
  datacenters = var.datacenters
  type        = "service"

  group "token-exchange" {
    network {
      mode = "bridge"
      port "http" {
        to = 8080
      }
    }

    service {
      name         = "token-exchange-ingress"
      port         = "http"
      address_mode = "host"
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.token-exchange.rule=Host(`token-exchange.${var.ingress_domain}`)",
        "traefik.http.routers.token-exchange.entrypoints=web",
        "traefik.http.routers.token-exchange.service=token-exchange-ingress",
      ]
    }

    service {
      name = "token-exchange"
      port = "http"
      connect {
        sidecar_service {
          proxy {
            upstreams {
              destination_name = "keycloak"
              local_bind_port  = 18080
            }
          }
        }
      }
      check {
        type         = "http"
        address_mode = "host"
        path         = "/healthz"
        port         = "http"
        interval     = "10s"
        timeout      = "2s"
      }
    }

    task "token-exchange" {
      driver = "docker"

      identity {
        name = "vault_default"
        aud  = ["vault.io"]
        ttl  = "1h"
      }

      vault {
        role = "hashistack-token-exchange"
      }

      config {
        image = var.token_exchange_image
        ports = ["http"]
      }

      env {
        IDENTITY_BROKER_KEYCLOAK_URL                     = "http://127.0.0.1:18080"
        IDENTITY_BROKER_KEYCLOAK_REALM                   = "demo"
        IDENTITY_BROKER_KEYCLOAK_TOKEN_EXCHANGE_AUDIENCE = "user-mcp"
        IDENTITY_BROKER_OBO_CLIENT_ID                    = "token-exchange"
        IDENTITY_BROKER_VAULT_ADDR                       = var.vault_addr
        IDENTITY_BROKER_VAULT_TLS_VERIFY                 = "false"
        IDENTITY_BROKER_ACTOR_ISSUER                     = local.actor_issuer
        IDENTITY_BROKER_ACTOR_AUDIENCE                   = "agent-actor"
        UVICORN_HOST                                     = "0.0.0.0"
        UVICORN_PORT                                     = "8080"
      }

      template {
        data        = <<EOH
IDENTITY_BROKER_OBO_CLIENT_SECRET={{ with secret "hashistack/data/token-exchange" }}{{ .Data.data.obo_client_secret }}{{ end }}
EOH
        destination = "secrets/token-exchange.env"
        env         = true
      }

      resources {
        cpu    = 300
        memory = 256
      }
    }
  }
}
