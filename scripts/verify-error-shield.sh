#!/usr/bin/env bash
# Assert that the gateway's error responses carry no LiteLLM signature.
#
# Checks the three leaks described in docs/error-sanitization.md:
#   1. no `x-litellm-*` response header,
#   2. no `litellm.` prefix or provider-SDK class name in the message,
#   3. the message is still populated (a blank message would also pass 1 and 2).
#
# Usage:
#   GATEWAY_URL=http://<elb-private-ip> LITELLM_API_KEY=sk-... ./scripts/verify-error-shield.sh
# Run it from inside the VPC (or through the bastion): the ELB is internal.
set -euo pipefail

BASE="${GATEWAY_URL:-http://127.0.0.1:4000}"
KEY="${LITELLM_API_KEY:-${LITELLM_MASTER_KEY:-}}"
MODEL="${VERIFY_MODEL:-}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
note() { printf '  %-52s %s\n' "$1" "$2"; }

if [ -z "$KEY" ]; then
  echo "set LITELLM_API_KEY (or LITELLM_MASTER_KEY) to a key that can call the gateway" >&2
  exit 2
fi

if [ -z "$MODEL" ]; then
  MODEL="$(curl -s -m 10 -H "Authorization: Bearer $KEY" "$BASE/v1/models" |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["data"][0]["id"])' 2>/dev/null || true)"
fi
if [ -z "$MODEL" ]; then
  echo "could not resolve a model from $BASE/v1/models; set VERIFY_MODEL" >&2
  exit 2
fi

check() {
  local name="$1" payload="$2"
  curl -s -D "$TMP/h" -o "$TMP/b" -m 30 -X POST "$BASE/v1/chat/completions" \
    -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
    -d "$payload" >/dev/null 2>&1 || true

  local headers body
  headers="$(grep -ci '^x-litellm' "$TMP/h" || true)"
  body="$(cat "$TMP/b")"

  if [ "${headers:-0}" -gt 0 ]; then
    note "$name: x-litellm-* headers" "FAIL ($headers)"
    fail=1
  else
    note "$name: x-litellm-* headers" "ok"
  fi

  if printf '%s' "$body" | grep -qE 'litellm\.|OpenAIException|APIConnectionError|LiteLLM: model group'; then
    note "$name: signature in message" "FAIL"
    printf '    body: %.200s\n' "$body"
    fail=1
  else
    note "$name: signature in message" "ok"
  fi

  if printf '%s' "$body" | grep -qE '"(message|detail)"\s*:\s*""'; then
    note "$name: message not empty" "FAIL"
    fail=1
  else
    note "$name: message not empty" "ok"
  fi
}

echo "gateway: $BASE  model: $MODEL"

# 1. Malformed body: the proxy rejects it before reaching the provider.
check "malformed messages" \
  "{\"model\":\"$MODEL\",\"messages\":\"not-a-list\"}"

# 2. Eleven images: an upstream 400 that LiteLLM wraps in its own exception.
IMAGES="$(python3 - "$MODEL" <<'PY'
import json, sys
model = sys.argv[1]
imgs = [{"type": "image_url", "image_url": {"url": f"https://example.invalid/{i}.png"}} for i in range(11)]
print(json.dumps({"model": model, "messages": [{"role": "user", "content": [{"type": "text", "text": "hi"}] + imgs}]}))
PY
)"
check "eleven images" "$IMAGES"

if [ "$fail" -ne 0 ]; then
  echo
  echo "error shield: FAILED (is errorShield.enabled=true deployed?)" >&2
  exit 1
fi

echo
echo "error shield: responses are clean"
