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

variable "opa_gov_image" {
  type    = string
  default = "panchalravi/agentguard-opa-gov-api:latest"
}

job "opa-gov-api" {
  datacenters = var.datacenters
  type        = "service"

  group "opa-gov-api" {
    network {
      mode = "bridge"
      port "http" {
        to = 8000
      }
    }

    service {
      name         = "opa-gov-ingress"
      port         = "http"
      address_mode = "host"
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.opa-gov.rule=Host(`opa-gov.${var.ingress_domain}`)",
        "traefik.http.routers.opa-gov.entrypoints=web",
        "traefik.http.routers.opa-gov.service=opa-gov-ingress",
      ]
    }

    service {
      name = "opa-gov-api"
      port = "http"
      connect {
        sidecar_service {
          proxy {
            upstreams {
              destination_name = "opa-service"
              local_bind_port  = 18181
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

    task "api" {
      driver = "docker"

      config {
        image = var.opa_gov_image
        ports = ["http"]
      }

      env {
        PORT                = "8000"
        OPA_BASE_URL        = "http://127.0.0.1:18181"
        OPA_TIMEOUT_SECONDS = "5"
        OPA_FAIL_MODE       = "open"
        OPA_MASK_UNWRAP     = "true"
        LOG_LEVEL           = "INFO"
        LOG_SERVICE_NAME    = "opa-gov-api"
      }

      resources {
        cpu    = 200
        memory = 256
      }
    }
  }
}
