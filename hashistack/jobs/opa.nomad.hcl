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

variable "opa_image" {
  type    = string
  default = "openpolicyagent/opa:latest"
}

job "opa" {
  datacenters = var.datacenters
  type        = "service"

  group "opa" {
    network {
      mode = "bridge"
      port "http" {
        to = 8181
      }
    }

    service {
      name         = "opa-ingress"
      port         = "http"
      address_mode = "host"
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.opa.rule=Host(`opa.${var.ingress_domain}`)",
        "traefik.http.routers.opa.entrypoints=web",
        "traefik.http.routers.opa.service=opa-ingress",
      ]
    }

    service {
      name = "opa-service"
      port = "http"
      connect {
        sidecar_service {}
      }
      check {
        type         = "http"
        address_mode = "host"
        path         = "/health"
        port         = "http"
        interval     = "10s"
        timeout      = "2s"
      }
    }

    task "opa" {
      driver = "docker"

      identity {
        name = "vault_default"
        aud  = ["vault.io"]
        ttl  = "1h"
      }

      vault {
        role = "hashistack-opa"
      }

      config {
        image = var.opa_image
        ports = ["http"]
        args = [
          "run",
          "--server",
          "--watch",
          "--ignore=.*",
          "--addr=0.0.0.0:8181",
          "/policies",
        ]
        mount {
          type     = "bind"
          target   = "/policies"
          source   = "local/policies"
          readonly = true
          bind_options {
            propagation = "rprivate"
          }
        }
      }

      template {
        data        = <<EOH
{{ with secret "opa-policies/data/bundle" }}{{ index .Data.data "mcp_pep.rego" }}{{ end }}
EOH
        destination = "local/policies/mcp_pep.rego"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data        = <<EOH
{{ with secret "opa-policies/data/bundle" }}{{ index .Data.data "prompt_injection.rego" }}{{ end }}
EOH
        destination = "local/policies/prompt_injection.rego"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data        = <<EOH
{{ with secret "opa-policies/data/bundle" }}{{ index .Data.data "code_safety.rego" }}{{ end }}
EOH
        destination = "local/policies/code_safety.rego"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data        = <<EOH
{{ with secret "opa-policies/data/bundle" }}{{ index .Data.data "pii_filter.rego" }}{{ end }}
EOH
        destination = "local/policies/pii_filter.rego"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data        = <<EOH
{{ with secret "opa-policies/data/bundle" }}{{ index .Data.data "patterns.rego" }}{{ end }}
EOH
        destination = "local/policies/patterns.rego"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data        = <<EOH
{{ with secret "opa-policies/data/mcp-authz/catalog" }}{{ .Data.data | toJSON }}{{ end }}
EOH
        destination = "local/policies/catalog.json"
        perms       = "644"
        change_mode = "noop"
      }

      resources {
        cpu    = 300
        memory = 256
      }
    }
  }
}
