#!/usr/bin/env bash
# Protocol-level smoke test of every platform service, executed from a pod
# inside the cluster (the only place with the right DNS and network access).
set -uo pipefail

KUBECONFIG="${KUBECONFIG:-$HOME/.kube/lab}"
export KUBECONFIG

PROBE_IMAGE="${PROBE_IMAGE:-docker.io/nicolaka/netshoot:v0.13}"

read -r -d '' SCRIPT <<'EOS'
set -u
pass=0; fail=0
check() {
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf '  \033[32mPASS\033[0m  %s\n' "$name"; pass=$((pass+1))
  else
    printf '  \033[31mFAIL\033[0m  %s\n' "$name"; fail=$((fail+1))
  fi
}

echo "== object storage =="
check "MinIO health"        curl -fsS --max-time 5 http://minio.data.svc.cluster.local:9000/minio/health/live
check "MinIO console"       curl -fsS --max-time 5 http://minio.data.svc.cluster.local:9001/

echo "== databases and cache =="
check "PostgreSQL 5432"     nc -z -w 3 pg-rw.data.svc.cluster.local 5432
check "Valkey 6379"         nc -z -w 3 valkey.data.svc.cluster.local 6379
check "Valkey PING"         sh -c 'valkey-cli -h valkey.data.svc.cluster.local ping 2>/dev/null || nc -z -w 3 valkey.data.svc.cluster.local 6379'

echo "== streaming and queues =="
check "Kafka bootstrap 9092" nc -z -w 3 kafka-bootstrap.data.svc.cluster.local 9092
check "ElasticMQ ListQueues" curl -fsS --max-time 5 "http://elasticmq.data.svc.cluster.local:9324/?Action=ListQueues"

echo "== messaging =="
check "Mailpit API"         curl -fsS --max-time 5 http://mailpit.messaging.svc.cluster.local:8025/api/v1/info
check "Mailpit SMTP 1025"   nc -z -w 3 mailpit.messaging.svc.cluster.local 1025
check "ntfy health"         curl -fsS --max-time 5 http://ntfy.messaging.svc.cluster.local/v1/health
check "ntfy publish"        curl -fsS --max-time 5 -d "smoke test" http://ntfy.messaging.svc.cluster.local/lab-smoke

echo "== identity =="
check "Keycloak realm"      curl -fsS --max-time 8 http://keycloak.identity.svc.cluster.local:8080/realms/master

echo "== ai =="
check "LiteLLM liveliness"  curl -fsS --max-time 5 http://litellm.ai.svc.cluster.local:4000/health/liveliness
check "llama-server health" curl -fsS --max-time 5 http://llama.ai.svc.cluster.local:8080/health

echo "== ingress (TLS) =="
check "demo over HTTPS"     curl -kfsS --max-time 8 --resolve demo.lab.internal:443:192.168.1.60https://demo.lab.internal/

echo
echo "smoke: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
EOS

echo "Running the smoke test inside a pod ($PROBE_IMAGE)..."
kubectl run lab-smoke \
  --namespace default \
  --rm -i --restart=Never \
  --image="$PROBE_IMAGE" \
  --command -- /bin/bash -c "$SCRIPT" </dev/null
