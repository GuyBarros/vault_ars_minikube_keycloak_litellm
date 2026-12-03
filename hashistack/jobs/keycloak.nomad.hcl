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

variable "keycloak_image" {
  type    = string
  default = "keycloak-vault-rar:local"
}

variable "keycloak_port" {
  type    = number
  default = 8081
}

job "keycloak" {
  datacenters = var.datacenters
  type        = "service"

  group "keycloak" {
    network {
      mode = "bridge"
      port "http" {
        static = var.keycloak_port
        to     = 8080
      }
      port "management" {
        to = 9000
      }
    }

    service {
      name         = "keycloak-ingress"
      port         = "http"
      address_mode = "host"
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.keycloak.rule=Host(`keycloak.${var.ingress_domain}`)",
        "traefik.http.routers.keycloak.entrypoints=web",
        "traefik.http.routers.keycloak.service=keycloak-ingress",
      ]
    }

    service {
      name = "keycloak"
      port = "http"
      connect {
        sidecar_service {
          proxy {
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
        path         = "/health/ready"
        port         = "management"
        interval     = "10s"
        timeout      = "3s"
      }
    }

    restart {
      attempts = 15
      interval = "30m"
      delay    = "20s"
      mode     = "delay"
    }

    update {
      health_check      = "checks"
      min_healthy_time  = "20s"
      healthy_deadline  = "8m"
      progress_deadline = "10m"
    }

    task "keycloak" {
      driver = "docker"

      identity {
        name = "vault_default"
        aud  = ["vault.io"]
        ttl  = "1h"
      }

      vault {
        role = "hashistack-keycloak"
      }

      config {
        image = var.keycloak_image
        ports = ["http", "management"]
        args  = ["start-dev", "--import-realm"]
        mount {
          type     = "bind"
          target   = "/opt/keycloak/data/import"
          source   = "local/import"
          readonly = true
          bind_options {
            propagation = "rprivate"
          }
        }
      }

      env {
        KC_BOOTSTRAP_ADMIN_USERNAME     = "admin"
        KC_DB                           = "postgres"
        KC_DB_URL                       = "jdbc:postgresql://127.0.0.1:15432/keycloak"
        KC_HOSTNAME                     = var.public_keycloak_url
        KC_HOSTNAME_BACKCHANNEL_DYNAMIC = "true"
        KC_PROXY_HEADERS                = "xforwarded"
        KC_HTTP_MANAGEMENT_PORT         = "9000"
        KC_HEALTH_ENABLED               = "true"
      }

      template {
        data        = <<EOH
KC_BOOTSTRAP_ADMIN_PASSWORD={{ with secret "hashistack/data/keycloak" }}{{ .Data.data.admin_password }}{{ end }}
KC_DB_USERNAME={{ with secret "hashistack/data/postgres" }}{{ .Data.data.username }}{{ end }}
KC_DB_PASSWORD={{ with secret "hashistack/data/postgres" }}{{ .Data.data.password }}{{ end }}
EOH
        destination = "secrets/keycloak.env"
        env         = true
      }

      template {
        data        = <<EOH
{{ with secret "hashistack/data/keycloak" }}{{ .Data.data.realm }}{{ end }}
EOH
        destination = "local/import/demo-realm.json"
        perms       = "644"
        change_mode = "noop"
      }

      resources {
        cpu    = 1000
        memory = 1024
      }
    }
  }
}
