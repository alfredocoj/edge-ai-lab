#!/usr/bin/env bash
# Create a LiteLLM virtual key with a budget and an allowed model list.
set -euo pipefail

NAME="${1:?usage: llm-key.sh <key-alias>}"
SECRETS="${LAB_SECRETS:-$HOME/.lab-secrets.yml}"
BASE="${LITELLM_URL:-https://llm.lab.internal}"

if [[ ! -f "$SECRETS" ]]; then
  echo "Secrets file not found: $SECRETS" >&2
  exit 1
fi

MASTER=$(python3 - "$SECRETS" <<'PY'
import sys, yaml
with open(sys.argv[1]) as fh:
    print(yaml.safe_load(fh)["litellm_master_key"])
PY
)

curl -fsS -X POST "$BASE/key/generate" \
  -H "Authorization: Bearer $MASTER" \
  -H "Content-Type: application/json" \
  -d "{\"key_alias\":\"$NAME\",\"models\":[\"lab-fast\",\"lab-deep\"],\"max_budget\":5.0,\"budget_duration\":\"30d\"}" \
  | python3 -c 'import json,sys; k=json.load(sys.stdin); print("key:", k.get("key")); print("alias:", k.get("key_alias"))'
