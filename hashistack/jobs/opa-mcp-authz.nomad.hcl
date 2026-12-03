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

variable "opa_envoy_image" {
  type    = string
  default = "openpolicyagent/opa:latest-envoy-static"
}

job "opa-mcp-authz" {
  datacenters = var.datacenters
  type        = "service"

  group "opa-mcp-authz" {
    network {
      mode = "bridge"
      port "grpc" {
        to = 9191
      }
      port "diag" {
        to = 8282
      }
    }

    service {
      name         = "opa-mcp-ingress"
      port         = "diag"
      address_mode = "host"
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.opa-mcp.rule=Host(`opa-mcp.${var.ingress_domain}`)",
        "traefik.http.routers.opa-mcp.entrypoints=web",
        "traefik.http.routers.opa-mcp.service=opa-mcp-ingress",
      ]
    }

    service {
      name         = "opa-mcp-grpc-ingress"
      port         = "grpc"
      address_mode = "host"
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.opa-mcp-grpc.rule=Host(`opa-mcp-grpc.${var.ingress_domain}`)",
        "traefik.http.routers.opa-mcp-grpc.entrypoints=web",
        "traefik.http.routers.opa-mcp-grpc.service=opa-mcp-grpc-ingress",
        "traefik.http.services.opa-mcp-grpc-ingress.loadbalancer.server.scheme=h2c",
      ]
    }

    service {
      name = "opa-mcp-authz"
      port = "grpc"
      connect {
        sidecar_service {}
      }
      check {
        type         = "http"
        address_mode = "host"
        path         = "/health"
        port         = "diag"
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
        role = "hashistack-opa-mcp-authz"
      }

      config {
        image = var.opa_envoy_image
        ports = ["grpc", "diag"]
        args = [
          "run",
          "--server",
          "--config-file=/config/config.yaml",
          "--addr=127.0.0.1:8181",
          "--diagnostic-addr=0.0.0.0:8282",
          "--log-level=info",
          "--log-format=json",
          "--ignore=.*",
          "--watch",
          "/policy",
          "/vault-secrets",
        ]
        mount {
          type     = "bind"
          target   = "/config"
          source   = "local/config"
          readonly = true
          bind_options {
            propagation = "rprivate"
          }
        }
        mount {
          type     = "bind"
          target   = "/policy"
          source   = "local/policy"
          readonly = true
          bind_options {
            propagation = "rprivate"
          }
        }
        mount {
          type     = "bind"
          target   = "/vault-secrets"
          source   = "local/data"
          readonly = true
          bind_options {
            propagation = "rprivate"
          }
        }
      }

      template {
        data        = <<EOH
plugins:
  envoy_ext_authz_grpc:
    addr: :9191
    path: mcp/authz/decision
    dry-run: false
    enable-reflection: true
decision_logs:
  console: true
status:
  console: true
EOH
        destination = "local/config/config.yaml"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data        = file("${var.repo_root}/opa-mcp-auth/policy/mcp/authz/mcp_authz.rego")
        destination = "local/policy/mcp_authz.rego"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data        = <<EOH
{{ with secret "opa-policies/data/mcp-authz/catalog" }}{"policy":{"mcp_authz":{{ .Data.data | toJSON }}}}{{ end }}
EOH
        destination = "local/data/data.json"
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
