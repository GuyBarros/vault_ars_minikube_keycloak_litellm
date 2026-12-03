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

variable "web_image" {
  type    = string
  default = "panchalravi/agentguard-web-app:latest"
}

variable "web_port" {
  type    = number
  default = 8080
}

job "web" {
  datacenters = var.datacenters
  type        = "service"

  group "web" {
    network {
      mode = "bridge"
      port "http" {
        static = var.web_port
        to     = 8080
      }
    }

    service {
      name         = "web-ingress"
      port         = "http"
      address_mode = "host"
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.web.rule=Host(`web.${var.ingress_domain}`)",
        "traefik.http.routers.web.entrypoints=web",
        "traefik.http.routers.web.service=web-ingress",
      ]
    }

    service {
      name = "web"
      port = "http"
      connect {
        sidecar_service {
          proxy {
            upstreams {
              destination_name = "litellm-gateway"
              local_bind_port  = 14000
            }
            upstreams {
              destination_name = "keycloak"
              local_bind_port  = 18080
            }
          }
        }
      }
    }

    task "web" {
      driver = "docker"

      identity {
        name = "vault_default"
        aud  = ["vault.io"]
        ttl  = "1h"
      }

      vault {
        role = "hashistack-web"
      }

      config {
        image = var.web_image
        ports = ["http"]
      }

      env {
        KEYCLOAK_CLIENT_ID         = "web"
        KEYCLOAK_BASE_URL          = var.public_keycloak_url
        KEYCLOAK_INTERNAL_BASE_URL = "http://127.0.0.1:18080"
        KEYCLOAK_REALM             = "demo"
        KEYCLOAK_REDIRECT_URI      = "${var.public_web_url}/api/auth/callback"
        KEYCLOAK_LOGOUT_URI        = "${var.public_web_url}/"
        KEYCLOAK_SCOPES            = "openid profile email Agent.Invoke"
        AI_AGENT_API_URL           = "http://127.0.0.1:14000"
      }

      template {
        data        = <<EOH
KEYCLOAK_CLIENT_SECRET={{ with secret "hashistack/data/web" }}{{ .Data.data.client_secret }}{{ end }}
SESSION_PASSWORD={{ with secret "hashistack/data/web" }}{{ .Data.data.session_password }}{{ end }}
EOH
        destination = "secrets/web.env"
        env         = true
      }

      resources {
        cpu    = 300
        memory = 256
      }
    }
  }
}
