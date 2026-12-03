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

variable "litellm_image" {
  type    = string
  default = "ghcr.io/berriai/litellm:v1.105.3"
}

variable "litellm_port" {
  type    = number
  default = 4000
}

job "litellm-gateway" {
  datacenters = var.datacenters
  type        = "service"

  group "litellm-gateway" {
    network {
      mode = "bridge"
      port "http" {
        static = var.litellm_port
        to     = 4000
      }
    }

    service {
      name         = "litellm-ingress"
      port         = "http"
      address_mode = "host"
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.litellm.rule=Host(`litellm.${var.ingress_domain}`)",
        "traefik.http.routers.litellm.entrypoints=web",
        "traefik.http.routers.litellm.service=litellm-ingress",
      ]
    }

    service {
      name = "litellm-gateway"
      port = "http"
      meta {
        agent-tool-authz-role = "agent"
      }
      connect {
        sidecar_service {
          proxy {
            upstreams {
              destination_name = "ai-agent"
              local_bind_port  = 18000
            }
            upstreams {
              destination_name = "user-mcp"
              local_bind_port  = 18090
            }
            upstreams {
              destination_name = "opa-service"
              local_bind_port  = 18181
            }
            upstreams {
              destination_name = "opa-gov-api"
              local_bind_port  = 18001
            }
            upstreams {
              destination_name = "keycloak"
              local_bind_port  = 18080
            }
            upstreams {
              destination_name = "postgres"
              local_bind_port  = 15432
            }
          }
        }
      }
      check {
        type         = "http"
        address_mode = "host"
        path         = "/health/liveliness"
        port         = "http"
        interval     = "10s"
        timeout      = "3s"
        check_restart {
          grace = "90s"
          limit = 40
        }
      }
    }

    update {
      health_check      = "checks"
      min_healthy_time  = "20s"
      healthy_deadline  = "6m"
      progress_deadline = "8m"
    }

    task "litellm-gateway" {
      driver = "docker"

      identity {
        name = "vault_default"
        aud  = ["vault.io"]
        ttl  = "1h"
      }

      vault {
        role = "hashistack-litellm"
      }

      config {
        image       = var.litellm_image
        ports       = ["http"]
        args        = ["--config", "/app/config.yaml", "--port", "4000"]
        extra_hosts = ["host.docker.internal:host-gateway"]
        mount {
          type     = "bind"
          target   = "/app/config.yaml"
          source   = "local/litellm/config.yaml"
          readonly = true
          bind_options {
            propagation = "rprivate"
          }
        }
        mount {
          type     = "bind"
          target   = "/app/pdp_auth.py"
          source   = "local/litellm/pdp_auth.py"
          readonly = true
          bind_options {
            propagation = "rprivate"
          }
        }
        mount {
          type     = "bind"
          target   = "/app/pdp_guardrail.py"
          source   = "local/litellm/pdp_guardrail.py"
          readonly = true
          bind_options {
            propagation = "rprivate"
          }
        }
        mount {
          type     = "bind"
          target   = "/app/pdp_mcp.py"
          source   = "local/litellm/pdp_mcp.py"
          readonly = true
          bind_options {
            propagation = "rprivate"
          }
        }
        mount {
          type     = "bind"
          target   = "/app/audit_fields.py"
          source   = "local/litellm/audit_fields.py"
          readonly = true
          bind_options {
            propagation = "rprivate"
          }
        }
      }

      env {
        PYTHONPATH                          = "/app"
        LITELLM_MCP_CLIENT_TIMEOUT          = "150"
        LITELLM_MCP_TOOL_LISTING_TIMEOUT    = "30"
        PROXY_BASE_URL                      = var.public_litellm_url
        PROXY_LOGOUT_URL                    = "${var.public_keycloak_url}/realms/demo/protocol/openid-connect/logout?client_id=litellm&post_logout_redirect_uri=${var.public_litellm_url}/ui"
        GENERIC_CLIENT_ID                   = "litellm"
        GENERIC_AUTHORIZATION_ENDPOINT      = "${var.public_keycloak_url}/realms/demo/protocol/openid-connect/auth"
        GENERIC_TOKEN_ENDPOINT              = "http://127.0.0.1:18080/realms/demo/protocol/openid-connect/token"
        GENERIC_USERINFO_ENDPOINT           = "http://127.0.0.1:18080/realms/demo/protocol/openid-connect/userinfo"
        GENERIC_SCOPE                       = "openid profile email roles"
        GENERIC_CLIENT_USE_PKCE             = "true"
        GENERIC_USER_ID_ATTRIBUTE           = "preferred_username"
        GENERIC_USER_EMAIL_ATTRIBUTE        = "email"
        GENERIC_USER_DISPLAY_NAME_ATTRIBUTE = "preferred_username"
        GENERIC_INCLUDE_TOKEN_CLAIMS        = "true"
        GENERIC_ROLE_MAPPINGS_GROUP_CLAIM   = "groups"
        GENERIC_ROLE_MAPPINGS_DEFAULT_ROLE  = "internal_user_viewer"
        GENERIC_ROLE_MAPPINGS_ROLES         = "{'proxy_admin': ['admin'], 'internal_user': ['writer'], 'internal_user_viewer': ['reader']}"
        PROXY_ADMIN_ID                      = "admin"
        UI_USERNAME                         = "admin"
        UI_PASSWORD                         = "admin"
        PEP_ACTOR_TOKEN_PATH                = "${NOMAD_SECRETS_DIR}/actor-token"
        PEP_OPA_URL                         = "http://127.0.0.1:18181"
        PEP_OPA_DECISION_PATH               = "/v1/data/mcp/pep/decision"
        PEP_MCP_SOURCE                      = "default/litellm-gateway"
        PEP_MCP_DEST                        = "default/user-mcp"
        PEP_MCP_AUDIENCE                    = "user-mcp"
        PEP_MCP_ISSUER                      = "${var.public_keycloak_url}/realms/demo"
        PEP_SUBJECT_ISSUER                  = "${var.public_keycloak_url}/realms/demo"
        PEP_SUBJECT_AUDIENCE                = "token-exchange"
        PEP_KEYCLOAK_JWKS_URL               = "http://127.0.0.1:18080/realms/demo/protocol/openid-connect/certs"
        PEP_INTROSPECT_CLIENT_ID            = "user-mcp"
        OPA_GOV_API_URL                     = "http://127.0.0.1:18001"
        OPENAI_API_KEY                      = ""
        ANTHROPIC_API_KEY                   = ""
      }

      template {
        data        = <<EOH
LITELLM_MASTER_KEY={{ with secret "hashistack/data/litellm" }}{{ .Data.data.master_key }}{{ end }}
GENERIC_CLIENT_SECRET={{ with secret "hashistack/data/litellm" }}{{ .Data.data.client_secret }}{{ end }}
DATABASE_URL=postgresql://{{ with secret "hashistack/data/postgres" }}{{ .Data.data.username }}:{{ .Data.data.password }}{{ end }}@127.0.0.1:15432/litellm
PEP_INTROSPECT_CLIENT_SECRET={{ with secret "hashistack/data/user-mcp" }}{{ .Data.data.client_secret }}{{ end }}
EOH
        destination = "secrets/litellm.env"
        env         = true
      }

      template {
        data        = <<EOH
{{ with secret "identity/oidc/token/agent-role" }}{{ .Data.token }}{{ end }}
EOH
        destination = "secrets/actor-token"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data = replace(replace(replace(
          file("${var.repo_root}/litellm-gateway/config.yaml"),
          "http://host.minikube.internal:11434/v1",
          var.ollama_api_base,
          ),
          "http://user-mcp.virtual.consul/mcp",
          "http://127.0.0.1:18090/mcp",
          ),
          "http://ai-agent.virtual.consul:8000",
          "http://127.0.0.1:18000",
        )
        destination = "local/litellm/config.yaml"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data        = file("${var.repo_root}/litellm-gateway/pdp_auth.py")
        destination = "local/litellm/pdp_auth.py"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data        = file("${var.repo_root}/litellm-gateway/pdp_guardrail.py")
        destination = "local/litellm/pdp_guardrail.py"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data        = file("${var.repo_root}/litellm-gateway/pdp_mcp.py")
        destination = "local/litellm/pdp_mcp.py"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data        = file("${var.repo_root}/litellm-gateway/audit_fields.py")
        destination = "local/litellm/audit_fields.py"
        perms       = "644"
        change_mode = "noop"
      }

      resources {
        cpu    = 1000
        memory = 2048
      }
    }
  }
}
