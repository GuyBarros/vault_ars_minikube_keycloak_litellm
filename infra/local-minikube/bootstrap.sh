#!/bin/bash
# Brings up the local minikube lab: minikube (docker driver) -> Consul
# Enterprise + Vault Enterprise (Helm, TLS, ACLs) -> Vault init/unseal.
# Helm values are rendered from the .tftpl templates in templates/ with
# envsubst.
#
# Does NOT configure the MCP-authz control plane (Vault JWT auth / DB secrets
# engine / Postgres / Consul ACL token) — that is configure.sh, run next.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$(dirname "$SCRIPT_DIR")"
TEMPLATES_DIR="$SCRIPT_DIR/templates"
GEN_DIR="$SCRIPT_DIR/generated"
source "$SCRIPT_DIR/local-config.sh"

PROFILE="local-minikube-demo"
CONSUL_NAMESPACE="consul"
VAULT_NAMESPACE="vault"
DATACENTER="dc1"
K8S_VERSION="v1.30.0"
MINIKUBE_CPUS="4"
MINIKUBE_MEMORY="8g"
CONSUL_CHART_VERSION="2.1.0"
VAULT_CHART_VERSION="0.28.1"
CONSUL_NODE_PORT="31501"
VAULT_NODE_PORT="31200"
WEB_NODE_PORT="30080"
KEYCLOAK_NODE_PORT="30081"
LITELLM_NODE_PORT="30083"
# Kubernetes only allows Service nodePort values in 30000-32767 (the values
# above), so the familiar host-side ports (8501/8200 for Consul/Vault, and the
# web app's own container port) are published as a *different* host-side port
# mapped onto each NodePort, via docker/podman's own port publishing.
CONSUL_HOST_PORT="8501"
VAULT_HOST_PORT="8200"
WEB_HOST_PORT="8080"
KEYCLOAK_HOST_PORT="8081"
LITELLM_HOST_PORT="4000"
# Published host<->node ports (docker/podman driver only) so these NodePort
# services are reachable at localhost:<port> from this machine directly, with
# no `kubectl port-forward` needed. Only takes effect at node-creation time -
# `minikube delete -p local-minikube-demo` first if the profile already
# exists without these published.
# Bound to loopback: the lab's logins are public knowledge, so it must not be
# reachable from the rest of the network.
PUBLISHED_PORTS="127.0.0.1:${CONSUL_HOST_PORT}:${CONSUL_NODE_PORT},127.0.0.1:${VAULT_HOST_PORT}:${VAULT_NODE_PORT},127.0.0.1:${WEB_HOST_PORT}:${WEB_NODE_PORT},127.0.0.1:${KEYCLOAK_HOST_PORT}:${KEYCLOAK_NODE_PORT},127.0.0.1:${LITELLM_HOST_PORT}:${LITELLM_NODE_PORT}"

for bin in minikube helm kubectl docker openssl jq envsubst uuidgen; do
  command -v "$bin" >/dev/null 2>&1 || { echo "missing required tool: $bin" >&2; exit 1; }
done

CONSUL_LICENSE="$INFRA_DIR/config/consul_license.hclic"
VAULT_LICENSE="$INFRA_DIR/config/vault_license.hclic"
[ -f "$CONSUL_LICENSE" ] || { echo "missing $CONSUL_LICENSE" >&2; exit 1; }
[ -f "$VAULT_LICENSE" ] || { echo "missing $VAULT_LICENSE" >&2; exit 1; }

mkdir -p "$GEN_DIR"
KC() { kubectl --context "$PROFILE" "$@"; }
HELM() { helm --kube-context "$PROFILE" "$@"; }

echo "=== 1. minikube ($PROFILE) ==="
if ! minikube status -p "$PROFILE" >/dev/null 2>&1; then
  if [ -n "${MINIKUBE_DRIVER:-}" ]; then
    # Explicit override (env var or local-config.sh): skip auto-detection.
    DRIVER="$MINIKUBE_DRIVER"
  else
    # Prefer a real Docker engine (Colima / Docker Desktop). Fall back to
    # Podman when `docker` is only a Podman shim (minikube's Docker preflight
    # rejects that).
    DRIVER=docker
    if ! docker info >/dev/null 2>&1; then
      DRIVER=podman
    elif docker version -f '{{.Server.Platform.Name}}' 2>/dev/null | grep -qi podman; then
      DRIVER=podman
    fi
  fi
  echo "minikube driver: $DRIVER"
  minikube start -p "$PROFILE" \
    --driver="$DRIVER" \
    --cpus="$MINIKUBE_CPUS" \
    --memory="$MINIKUBE_MEMORY" \
    --kubernetes-version="$K8S_VERSION" \
    --ports="$PUBLISHED_PORTS"
else
  echo "profile $PROFILE already running, skipping start"
fi
# The kicbase image boots dockerd, which sets iptables FORWARD policy to DROP
# and leaves it there after minikube stops it (containerd runtime). That drops
# all pod-to-pod traffic, including DNS. Re-run on every bootstrap: node
# restarts bring it back.
minikube -p "$PROFILE" ssh -- sudo iptables -P FORWARD ACCEPT
# The node inherits the host's DNS search domains (e.g. a corporate one) and
# kubelet copies them into every pod. With ndots:5, in-cluster names are tried
# against those domains first, and if the upstream resolver hangs on them the
# lookup times out. Drop them before any pod is created. Written via tee because
# /etc/resolv.conf is a mount, so `sed -i` can't replace it.
minikube -p "$PROFILE" ssh -- 'conf=$(grep -v "^search" /etc/resolv.conf); echo "$conf" | sudo tee /etc/resolv.conf >/dev/null'

echo "=== 2. Vault self-signed TLS ==="
if [ ! -f "$GEN_DIR/vault-fullchain.crt" ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 1825 -sha256 \
    -keyout "$GEN_DIR/ca.key" -out "$GEN_DIR/ca.crt" \
    -subj "/C=SG/ST=Singapore/L=Singapore/O=Demo Organization/OU=Demo Organization Vault Root Certification Authority/CN=Demo Root CA"

  openssl req -newkey rsa:2048 -nodes \
    -keyout "$GEN_DIR/vault.key" -out "$GEN_DIR/vault.csr" \
    -subj "/C=SG/ST=Singapore/L=Singapore/O=Demo Organization/OU=Development/CN=demo.server.vault"

  openssl x509 -req -in "$GEN_DIR/vault.csr" -CA "$GEN_DIR/ca.crt" -CAkey "$GEN_DIR/ca.key" -CAcreateserial \
    -out "$GEN_DIR/vault.crt" -days 1825 -sha256 \
    -extfile <(printf "subjectAltName=DNS:vault-0.vault-internal,DNS:vault.%s.svc.cluster.local,DNS:demo.server.vault,DNS:localhost,IP:127.0.0.1" "$VAULT_NAMESPACE")

  cat "$GEN_DIR/vault.crt" "$GEN_DIR/ca.crt" > "$GEN_DIR/vault-fullchain.crt"
else
  echo "TLS material already generated, skipping"
fi

echo "=== 3. Render Helm values (templates/*.tftpl) ==="
datacenter="$DATACENTER" consul_version="$CONSUL_IMAGE_VERSION" consul_node_port="$CONSUL_NODE_PORT" \
  envsubst '${datacenter} ${consul_version} ${consul_node_port}' \
  < "$TEMPLATES_DIR/consul-server-values.yaml.tftpl" > "$GEN_DIR/consul-values.yaml"

vault_version="$VAULT_IMAGE_VERSION" vault_node_port="$VAULT_NODE_PORT" \
  envsubst '${vault_version} ${vault_node_port}' \
  < "$TEMPLATES_DIR/vault-server-values.yaml.tftpl" > "$GEN_DIR/vault-values.yaml"

echo "=== 4. Consul (Enterprise, TLS + ACLs) ==="
KC create namespace "$CONSUL_NAMESPACE" --dry-run=client -o yaml | KC apply -f -
if [ ! -f "$GEN_DIR/consul_token" ]; then
  uuidgen | tr 'A-Z' 'a-z' > "$GEN_DIR/consul_token"
fi
KC -n "$CONSUL_NAMESPACE" create secret generic consul-ent-license \
  --from-file=key="$CONSUL_LICENSE" --dry-run=client -o yaml | KC apply -f -
KC -n "$CONSUL_NAMESPACE" create secret generic consul-bootstrap-token \
  --from-literal=token="$(cat "$GEN_DIR/consul_token")" --dry-run=client -o yaml | KC apply -f -
KC -n "$CONSUL_NAMESPACE" create secret generic vault-ca \
  --from-file=ca.crt="$GEN_DIR/ca.crt" --dry-run=client -o yaml | KC apply -f -
helm repo add hashicorp https://helm.releases.hashicorp.com >/dev/null 2>&1 || true
helm repo update hashicorp >/dev/null
# prometheus.enabled installs the chart's demo Prometheus, which scrapes the
# Envoy sidecars' latency histograms and backs the Consul UI's service metrics
# (ui.metrics defaults to http://prometheus-server). Set here rather than in
# the shared template so that template stays generic.
HELM upgrade --install consul hashicorp/consul \
  --namespace "$CONSUL_NAMESPACE" \
  --version "$CONSUL_CHART_VERSION" \
  --values "$GEN_DIR/consul-values.yaml" \
  --set prometheus.enabled=true \
  --wait --timeout 15m

# deploy-k8s manifests (ai-agent, web-app, consul-mcp-authz) all
# address each other via Consul's "<service>.virtual.consul" DNS names, which
# only resolve if cluster DNS forwards the "consul" zone to Consul's own DNS
# service - CoreDNS has no idea about that zone by default. Without this,
# every .virtual.consul lookup NXDOMAINs silently (ai-agent logs it as a
# non-fatal startup warning and just boots with zero MCP tools).
echo "=== 4b. Wire CoreDNS to forward the consul zone to Consul's DNS ==="
CONSUL_DNS_IP=$(KC -n "$CONSUL_NAMESPACE" get svc consul-dns -o jsonpath='{.spec.clusterIP}')
if ! KC -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' | grep -q '^consul:53'; then
  KC -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' > "$GEN_DIR/Corefile"
  cat >> "$GEN_DIR/Corefile" <<-EOT
	consul:53 {
	    errors
	    cache 30
	    forward . ${CONSUL_DNS_IP}
	}
	EOT
  KC -n kube-system create configmap coredns --from-file=Corefile="$GEN_DIR/Corefile" \
    --dry-run=client -o yaml | KC apply -f -
  KC -n kube-system rollout restart deployment coredns
  KC -n kube-system rollout status deployment coredns --timeout=60s
else
  echo "CoreDNS already forwards the consul zone, skipping"
fi

# Podman driver: minikube maps host.minikube.internal to fe80::1, which does
# not reach the Mac, so LiteLLM/ai-agent can't reach Ollama. The Mac is
# host.containers.internal (gvproxy) there - point CoreDNS at that instead.
HOST_GW_IP=$(minikube -p "$PROFILE" ssh -- getent ahostsv4 host.containers.internal 2>/dev/null | awk 'NR==1{print $1}')
if [ -n "$HOST_GW_IP" ] && ! KC -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' | grep -q "$HOST_GW_IP host.minikube.internal"; then
  echo "Podman driver: mapping host.minikube.internal -> $HOST_GW_IP in CoreDNS"
  KC -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' \
    | sed -E "s/^([[:space:]]*)[^[:space:]]+ host\.minikube\.internal$/\1$HOST_GW_IP host.minikube.internal/" > "$GEN_DIR/Corefile"
  KC -n kube-system create configmap coredns --from-file=Corefile="$GEN_DIR/Corefile" \
    --dry-run=client -o yaml | KC apply -f -
  KC -n kube-system rollout restart deployment coredns
  KC -n kube-system rollout status deployment coredns --timeout=60s
fi

echo "=== 5. Vault (Enterprise, raft + TLS) ==="
KC create namespace "$VAULT_NAMESPACE" --dry-run=client -o yaml | KC apply -f -
KC -n "$VAULT_NAMESPACE" create secret generic vault-server-tls \
  --from-file=vault.crt="$GEN_DIR/vault-fullchain.crt" \
  --from-file=vault.key="$GEN_DIR/vault.key" \
  --from-file=vault.ca="$GEN_DIR/ca.crt" \
  --dry-run=client -o yaml | KC apply -f -
KC -n "$VAULT_NAMESPACE" create secret generic vault-ent-license \
  --from-file=license="$VAULT_LICENSE" --dry-run=client -o yaml | KC apply -f -
# vault-k8s rewrites the injector MutatingWebhookConfiguration's caBundle at
# runtime, so on re-runs Helm 4's server-side apply hits a field-manager
# conflict. --force-conflicts takes the field back (resetting it to the chart's
# empty value); recreating the injector pod makes it re-patch its CA
# immediately. Delete the pod rather than `rollout restart`: the chart's
# required pod anti-affinity means a surge pod can never schedule on a
# single-node minikube, so a rolling restart deadlocks.
HELM upgrade --install vault hashicorp/vault \
  --namespace "$VAULT_NAMESPACE" \
  --version "$VAULT_CHART_VERSION" \
  --values "$GEN_DIR/vault-values.yaml" \
  --force-conflicts \
  --timeout 15m
KC -n "$VAULT_NAMESPACE" delete pod -l app.kubernetes.io/name=vault-agent-injector --wait=true
KC -n "$VAULT_NAMESPACE" rollout status deployment vault-agent-injector --timeout=300s

echo "waiting for vault-0..."
until KC -n "$VAULT_NAMESPACE" get pod vault-0 >/dev/null 2>&1; do sleep 5; done
KC -n "$VAULT_NAMESPACE" wait --for=jsonpath='{.status.phase}'=Running pod/vault-0 --timeout=600s

echo "=== 6. Vault init/unseal ==="
echo "waiting for vault's HTTP listener to respond..."
# `vault status` exits 2 (not 0) when sealed - which it always is at this
# point, before we've unsealed it - so success here must be judged by
# getting parseable JSON back, not by the exit code.
vault_status=""
for i in $(seq 1 60); do
  candidate=$(KC -n "$VAULT_NAMESPACE" exec -c vault vault-0 -- sh -c 'VAULT_SKIP_VERIFY=true vault status -format=json' 2>/dev/null) || true
  if echo "$candidate" | jq -e . >/dev/null 2>&1; then
    vault_status="$candidate"
    break
  fi
  sleep 3
done
[ -n "$vault_status" ] || { echo "vault never responded to 'vault status'" >&2; exit 1; }

if echo "$vault_status" | jq -e '.initialized == false' >/dev/null; then
  # Write to a temp file and only keep it if it holds the keys, so a dropped
  # exec stream can't leave an empty vault_init.json behind.
  KC -n "$VAULT_NAMESPACE" exec -c vault vault-0 -- sh -c 'VAULT_SKIP_VERIFY=true vault operator init -n 1 -t 1 -format=json' > "$GEN_DIR/vault_init.json.tmp"
  mv "$GEN_DIR/vault_init.json.tmp" "$GEN_DIR/vault_init.json"
fi
unseal_key=$(jq -er '.unseal_keys_b64[0]' "$GEN_DIR/vault_init.json" 2>/dev/null) || {
  echo "Vault is initialized but $GEN_DIR/vault_init.json has no unseal key - the keys are lost." >&2
  echo "Reset Vault's storage, then re-run:" >&2
  echo "  kubectl --context $PROFILE -n $VAULT_NAMESPACE scale statefulset vault --replicas=0" >&2
  echo "  kubectl --context $PROFILE -n $VAULT_NAMESPACE delete pvc data-vault-0" >&2
  exit 1
}
KC -n "$VAULT_NAMESPACE" exec -c vault vault-0 -- sh -c "VAULT_SKIP_VERIFY=true vault operator unseal $unseal_key" >/dev/null
jq -r '.root_token' "$GEN_DIR/vault_init.json" > "$GEN_DIR/vault_token"

echo
echo "=== done ==="
echo "kube context: $PROFILE"
echo "consul token: $GEN_DIR/consul_token"
echo "vault token:  $GEN_DIR/vault_token"
echo
echo "Consul UI:  kubectl --context $PROFILE port-forward -n consul svc/consul-ui 8501:443"
echo "Vault UI:   kubectl --context $PROFILE port-forward -n vault svc/vault 8200:8200"
echo
echo "NOTE: the MCP-authz control plane (Vault JWT auth, DB secrets engine, Postgres,"
echo "Consul ACL token) is not set up yet — run 'make configure' next."
echo "The deploy-k8s app manifests (token-exchange, user-mcp, ai-agent, web-app) depend"
echo "on it and will not work end-to-end until that runs."
