#!/usr/bin/env bash
# Apply Consul config entries and submit the Nomad jobs.
# Run from anywhere. Vault seeding is separate; see hashistack/README.md.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

MODE="${1:-all}"
VARFILE="${ROOT}/hashistack/nomad.vars.hcl"
JOBS=(
  traefik
  postgres
  keycloak
  opa
  opa-gov-api
  opa-mcp-authz
  token-exchange
  user-mcp
  litellm-gateway
  ai-agent
  web
  consul-mcp-authz
)

if [[ "$MODE" != "--jobs-only" ]]; then
  command -v consul >/dev/null
  for entry in "$ROOT"/hashistack/consul/*.hcl; do
    echo "consul config write ${entry#"$ROOT"/}"
    consul config write "$entry"
  done
fi

if [[ "$MODE" != "--consul-only" ]]; then
  command -v nomad >/dev/null
  for job in "${JOBS[@]}"; do
    echo "nomad job run ${job}"
    nomad job run \
      -var-file="$VARFILE" \
      -var "repo_root=${ROOT}" \
      "${ROOT}/hashistack/jobs/${job}.nomad.hcl"
  done
fi
