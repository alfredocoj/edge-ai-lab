#!/usr/bin/env bash
# Automated acceptance checklist for the lab.
# Read-only: it only inspects the cluster.
set -uo pipefail

KUBECONFIG="${KUBECONFIG:-$HOME/.kube/lab}"
export KUBECONFIG

PASS=0
FAIL=0
WARN=0

ok()   { printf '  \033[32mPASS\033[0m  %s\n' "$1"; PASS=$((PASS + 1)); }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; FAIL=$((FAIL + 1)); }
warn() { printf '  \033[33mWARN\033[0m  %s\n' "$1"; WARN=$((WARN + 1)); }
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing dependency: $1" >&2; exit 2; }; }
need kubectl

if [[ ! -f "$KUBECONFIG" ]]; then
  echo "No kubeconfig at $KUBECONFIG — run 'make kubeconfig' first." >&2
  exit 2
fi

section "Cluster"
if kubectl cluster-info >/dev/null 2>&1; then ok "API server reachable"; else bad "API server unreachable"; fi

nodes=$(kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready"' | wc -l | tr -d ' ')
[[ "$nodes" -ge 3 ]] && ok "$nodes/3 nodes Ready" || bad "$nodes/3 nodes Ready"

arch=$(kubectl get nodes -o jsonpath='{.items[*].status.nodeInfo.architecture}' | tr ' ' '\n' | sort -u | tr '\n' ' ')
[[ "$arch" == "amd64 " ]] && ok "all nodes amd64" || warn "node architectures: ${arch:-unknown}"

section "Networking"
if kubectl -n kube-system get ds cilium >/dev/null 2>&1; then
  ready=$(kubectl -n kube-system get ds cilium -o jsonpath='{.status.numberReady}')
  want=$(kubectl -n kube-system get ds cilium -o jsonpath='{.status.desiredNumberScheduled}')
  [[ "$ready" == "$want" ]] && ok "Cilium $ready/$want ready" || bad "Cilium $ready/$want ready"
else
  bad "Cilium DaemonSet not found"
fi

if kubectl get netpol -A --no-headers 2>/dev/null | grep -q .; then
  ok "NetworkPolicy objects are present"
else
  warn "no NetworkPolicy objects found"
fi

lb=$(kubectl get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.name}={.status.loadBalancer.ingress[0].ip}{"\n"}{end}')
if echo "$lb" | grep -q '=192.168.1.'; then ok "LoadBalancer IPs allocated ($(echo "$lb" | tr '\n' ' '))"; else bad "no LoadBalancer IP from the Cilium pool"; fi

section "Storage"
kubectl get storageclass local-path >/dev/null 2>&1 && ok "StorageClass local-path" || bad "StorageClass local-path missing"
kubectl get storageclass nfs-rwx >/dev/null 2>&1 && ok "StorageClass nfs-rwx" || warn "StorageClass nfs-rwx not installed (optional)"
bound=$(kubectl get pvc -A --no-headers 2>/dev/null | grep -c Bound)
pending=$(kubectl get pvc -A --no-headers 2>/dev/null | grep -c Pending)
[[ "$pending" -eq 0 ]] && ok "$bound PVCs Bound" || bad "$pending PVCs Pending"

section "GitOps"
if kubectl -n argo-cd get deploy argo-cd-argocd-server >/dev/null 2>&1; then
  ok "Argo CD installed"
  total=$(kubectl -n argo-cd get applications --no-headers 2>/dev/null | wc -l | tr -d ' ')
  synced=$(kubectl -n argo-cd get applications --no-headers 2>/dev/null | awk '$2 == "Synced"' | wc -l | tr -d ' ')
  healthy=$(kubectl -n argo-cd get applications --no-headers 2>/dev/null | awk '$3 == "Healthy"' | wc -l | tr -d ' ')
  [[ "$total" -gt 0 && "$synced" == "$total" ]] && ok "$synced/$total applications Synced" || warn "$synced/$total Synced"
  [[ "$total" -gt 0 && "$healthy" == "$total" ]] && ok "$healthy/$total applications Healthy" || warn "$healthy/$total Healthy"
else
  bad "Argo CD not installed"
fi

section "Policy"
policies=$(kubectl get clusterpolicy --no-headers 2>/dev/null | wc -l | tr -d ' ')
[[ "$policies" -ge 10 ]] && ok "$policies Kyverno cluster policies" || warn "$policies Kyverno policies (kyverno-policies is opt-in)"

if kubectl get clusterpolicy require-requests-limits >/dev/null 2>&1; then
  action=$(kubectl get clusterpolicy require-requests-limits -o jsonpath='{.spec.validationFailureAction}')
  ok "require-requests-limits is in $action"
fi

section "Platform services"
check_svc() { # namespace service
  kubectl -n "$1" get svc "$2" >/dev/null 2>&1 && ok "service $1/$2" || warn "service $1/$2 not enabled (opt-in)"
}
check_svc data minio
check_svc data valkey
check_svc data elasticmq
check_svc messaging mailpit
check_svc messaging ntfy
check_svc identity keycloak
check_svc ai litellm
check_svc ai llama

if kubectl -n data get cluster pg >/dev/null 2>&1; then
  phase=$(kubectl -n data get cluster pg -o jsonpath='{.status.phase}')
  [[ "$phase" == "Cluster in healthy state" ]] && ok "PostgreSQL: $phase" || bad "PostgreSQL: $phase"
fi

if kubectl -n data get kafka kafka >/dev/null 2>&1; then
  ok "Kafka CR present"
fi

section "LLM"
if curl -fsS --max-time 5 http://192.168.1.70:8080/health >/dev/null 2>&1; then
  ok "llama-server reachable on the Jetson"
else
  warn "llama-server not reachable (run 'make llm')"
fi
if kubectl -n ai exec deploy/litellm -- python -c "import urllib.request;urllib.request.urlopen('http://127.0.0.1:4000/health/liveliness')" >/dev/null 2>&1; then
  ok "LiteLLM is live"
else
  warn "LiteLLM not live yet"
fi

section "Summary"
printf '  %d passed, %d failed, %d warnings\n\n' "$PASS" "$FAIL" "$WARN"
[[ "$FAIL" -eq 0 ]] || exit 1
