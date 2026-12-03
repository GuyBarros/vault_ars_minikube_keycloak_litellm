# HashiStack deploy

Nomad jobs, Consul config entries, and Vault workload roles for this demo on an existing Consul, Nomad, and Vault cluster. This does not install that cluster. The minikube flow in `infra/local-minikube/` is unchanged.

Services keep the same names the lab uses (`web`, `ai-agent`, `litellm-gateway`, `user-mcp`, `token-exchange`, `keycloak`, `opa-service`, `opa-gov-api`). East-west calls go through Consul Connect upstreams on localhost. Browsers and operators reach every HTTP service through Traefik on port 80. `*.localhost` resolves to 127.0.0.1, so that default works when the browser is on the Nomad client running Traefik. For any other machine, set `ingress_domain` to a name that resolves to that client. Postgres stays on `postgres.service.consul:5432` because Vault's database plugin speaks Postgres, not HTTP.

| URL | Service |
| --- | --- |
| http://web.localhost | web app |
| http://keycloak.localhost | Keycloak |
| http://litellm.localhost | LiteLLM UI and API |
| http://ai-agent.localhost | ai-agent |
| http://token-exchange.localhost | token-exchange |
| http://user-mcp.localhost | user-mcp |
| http://opa.localhost | OPA (`mcp.pep`) |
| http://opa-gov.localhost | opa-gov-api |
| http://opa-mcp.localhost | opa-mcp-authz HTTP diagnostics |
| http://opa-mcp-grpc.localhost | opa-mcp-authz gRPC (h2c) |
| http://authz.localhost | consul-mcp-authz UI |
| http://authz-api.localhost | consul-mcp-authz API |
| http://traefik.localhost | Traefik dashboard |

These hostnames are also the OAuth issuer and redirect URLs (`public_keycloak_url`, `public_web_url`, `public_litellm_url`). Change `ingress_domain` and those three URLs together. `seed.sh` rewrites the realm's `localhost:8080` and `localhost:4000` redirects to `PUBLIC_WEB_URL` and `PUBLIC_LITELLM_URL` (same defaults). Re-run it before Keycloak imports the realm.

## What the cluster needs

- Nomad clients with the Docker driver and Consul Connect (bridge networking).
- Nomad workload identity wired to Vault. The jobs use `vault { role = "hashistack-..." }` and a `vault_default` identity with audience `vault.io`. On the Nomad servers:

```hcl
vault {
  enabled               = true
  address               = "http://vault.service.consul:8200"
  jwt_auth_backend_path = "jwt-nomad"
  default_identity {
    aud = ["vault.io"]
    ttl = "1h"
  }
}
```

- Consul service mesh enabled. Intentions in `consul/` are explicit allows. They matter when the intention default is deny.
- Vault reachable from tasks at `vault_addr` (default `http://vault.service.consul:8200`).
- Ollama on the Nomad client host, reachable at `ollama_api_base` (default `http://host.docker.internal:11434/v1`). The LiteLLM task adds `host.docker.internal:host-gateway`.
- The Keycloak image is built in this repo and is not published. Build it and make it available on every client (or push it and set `keycloak_image`):

```bash
docker build -t keycloak-vault-rar:local keycloak-providers/
```

Edit `hashistack/nomad.vars.hcl` for datacenter, Vault address, Consul HTTP address, and `ingress_domain`. The Nomad client that runs Traefik must resolve `consul_http_addr` and be able to bind port 80. Vault fetches JWKS from the Keycloak service address (`http://keycloak.service.consul:8081/...` by default), which is separate from the browser issuer `http://keycloak.localhost/realms/demo`.

## Order

```bash
export VAULT_ADDR=http://vault.service.consul:8200
export VAULT_TOKEN=...

./hashistack/vault/configure-nomad-auth.sh
./hashistack/vault/seed.sh
./hashistack/deploy.sh
```

`configure-nomad-auth.sh` writes policies, the `auth/jwt-nomad` roles, the OIDC `agent-role`, and a SPIFFE role for `ai-agent` when one is not already there. `NOMAD_JWKS_URL` must be a JWKS URL Vault itself can fetch (default `http://nomad.service.consul:4646/.well-known/jwks.json`).

`seed.sh` creates KV v2 mount `hashistack/`, generates passwords on first run, renders the Keycloak realm, and loads `opa-policies/bundle`. It prints the Keycloak admin password. Re-runs keep the existing secrets.

`deploy.sh` writes every Consul config entry, then submits jobs in dependency order. `--consul-only` and `--jobs-only` limit that. Submit from a checkout so `file()` can read the repo; the script passes `repo_root`.

After Postgres is accepting connections from Vault:

```bash
./hashistack/vault/configure-database.sh
```

`POSTGRES_HOST` defaults to `postgres.service.consul`. After Keycloak's ready check is passing:

```bash
./hashistack/vault/configure-keycloak-auth.sh
```

That configures `auth/jwt-keycloak`, Transform, and the demo user entities. Step-up codes are `vault read totp/code/user` (also `writer` and `admin`). If the SPIFFE issuer printed by `configure-nomad-auth.sh` is not `<vault_addr>/v1/spiffe`, resubmit token-exchange with `-var actor_issuer=<that url>`.

## Mesh

Connect upstreams the jobs dial:

| Local port | Service |
| --- | --- |
| 18080 | keycloak |
| 18081 | token-exchange |
| 18000 | ai-agent |
| 14000 | litellm-gateway |
| 18090 | user-mcp |
| 18181 | opa-service |
| 18001 | opa-gov-api |
| 15432 | postgres |

`litellm-gateway` copies the peer SPIFFE ID into `x-mesh-caller-spiffe` (same Lua filter as the minikube mesh). Admitted callers are `default/web` and `default/ai-agent`, so the services have to be registered in the Consul `default` namespace.

Catalog discovery in consul-mcp-authz stays off until `opa-policies/consul/mcp-authz-token` exists. Then resubmit with `-var consul_discovery=true`.

## Images

| Job | Default image |
| --- | --- |
| web | `panchalravi/agentguard-web-app:latest` |
| ai-agent | `panchalravi/agentguard-ai-agent:latest` |
| user-mcp | `panchalravi/agentguard-user-mcp:latest` |
| token-exchange | `panchalravi/agentguard-token-exchange:latest` |
| opa-gov-api | `panchalravi/agentguard-opa-gov-api:latest` |
| consul-mcp-authz | `panchalravi/consul-mcp-authz:latest` |
| litellm-gateway | `ghcr.io/berriai/litellm:v1.105.3` |
| opa | `openpolicyagent/opa:latest` |
| keycloak | `keycloak-vault-rar:local` |
| traefik | `traefik:v3.6` |

Override a job-local variable on the command line, for example `nomad job run -var-file=hashistack/nomad.vars.hcl -var repo_root=$PWD -var keycloak_image=registry.example/keycloak:26 hashistack/jobs/keycloak.nomad.hcl`.

Postgres data is the Docker volume `hashistack-pgdata`. Init SQL runs only on an empty volume. `docker volume rm hashistack-pgdata` on the client that ran the task resets it.
