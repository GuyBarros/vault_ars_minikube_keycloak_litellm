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

variable "postgres_image" {
  type    = string
  default = "postgres:16"
}

variable "postgres_port" {
  type    = number
  default = 5432
}

job "postgres" {
  datacenters = var.datacenters
  type        = "service"

  group "postgres" {
    network {
      mode = "bridge"
      port "db" {
        static = var.postgres_port
        to     = 5432
      }
    }

    service {
      name = "postgres"
      port = "db"
      connect {
        sidecar_service {}
      }
    }

    task "postgres" {
      driver = "docker"

      identity {
        name = "vault_default"
        aud  = ["vault.io"]
        ttl  = "1h"
      }

      vault {
        role = "hashistack-postgres"
      }

      config {
        image = var.postgres_image
        ports = ["db"]
        volumes = [
          "hashistack-pgdata:/var/lib/postgresql/data",
        ]
        mount {
          type     = "bind"
          target   = "/docker-entrypoint-initdb.d"
          source   = "local/init"
          readonly = true
          bind_options {
            propagation = "rprivate"
          }
        }
      }

      env {
        PGDATA = "/var/lib/postgresql/data/pgdata"
      }

      template {
        data        = <<EOH
POSTGRES_USER={{ with secret "hashistack/data/postgres" }}{{ .Data.data.username }}{{ end }}
POSTGRES_PASSWORD={{ with secret "hashistack/data/postgres" }}{{ .Data.data.password }}{{ end }}
POSTGRES_DB=postgres
EOH
        destination = "secrets/db.env"
        env         = true
      }

      template {
        data        = file("${var.repo_root}/hashistack/postgres/01-databases.sql")
        destination = "local/init/01-databases.sql"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data        = file("${var.repo_root}/hashistack/postgres/02-users.sql")
        destination = "local/init/02-users.sql"
        perms       = "644"
        change_mode = "noop"
      }

      template {
        data        = file("${var.repo_root}/hashistack/postgres/03-seed-users.sql")
        destination = "local/init/03-seed-users.sql"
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
