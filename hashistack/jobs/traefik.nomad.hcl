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

variable "traefik_image" {
  type    = string
  default = "traefik:v3.6"
}

variable "traefik_http_port" {
  type    = number
  default = 80
}

locals {
  consul_catalog_address = trimprefix(trimprefix(var.consul_http_addr, "https://"), "http://")
  consul_catalog_scheme  = substr(var.consul_http_addr, 0, 8) == "https://" ? "https" : "http"
}

job "traefik" {
  datacenters = var.datacenters
  type        = "service"

  group "traefik" {
    network {
      mode = "host"
      port "http" {
        static = var.traefik_http_port
      }
    }

    service {
      name = "traefik"
      port = "http"
      check {
        type     = "http"
        path     = "/ping"
        port     = "http"
        interval = "10s"
        timeout  = "2s"
      }
    }

    task "traefik" {
      driver = "docker"

      config {
        image        = var.traefik_image
        network_mode = "host"
        args         = ["--configFile=/local/traefik.yml"]
      }

      template {
        data        = <<EOH
entryPoints:
  web:
    address: ":${var.traefik_http_port}"
api:
  dashboard: true
ping:
  entryPoint: web
providers:
  file:
    directory: /local/dynamic
    watch: true
  consulCatalog:
    exposedByDefault: false
    prefix: traefik
    endpoint:
      address: "${local.consul_catalog_address}"
      scheme: ${local.consul_catalog_scheme}
log:
  level: INFO
EOH
        destination = "local/traefik.yml"
        change_mode = "restart"
      }

      template {
        data        = <<EOH
http:
  routers:
    dashboard:
      rule: "Host(`traefik.${var.ingress_domain}`)"
      entryPoints:
        - web
      service: api@internal
EOH
        destination = "local/dynamic/dashboard.yml"
        change_mode = "restart"
      }

      resources {
        cpu    = 200
        memory = 256
      }
    }
  }
}
