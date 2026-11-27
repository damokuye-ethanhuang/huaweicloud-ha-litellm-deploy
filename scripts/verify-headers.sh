#!/usr/bin/env bash
# Assert the gateway's response-header allow-list.
#
# Checks the three promises of the Envoy Lua filter (charts/litellm/files/
# response_headers.lua, attached by templates/envoyextensionpolicy.yaml):
#   1. no `x-litellm-*` header survives (the whitelist drops them all),
#   2. no `llm_provider-*` header proxied from the upstream survives,
#   3. the correlation id is present under its new name, `x-hwc-call-id`.
#
# It also proves the whitelist did not break framing: a normal JSON response
# keeps Content-Type, and a streamed response still arrives as chunked data
# (dropping Transfer-Encoding/Content-Length would truncate SSE).
#
# Usage:
#   GATEWAY_URL=https://<elb-private-ip> LITELLM_API_KEY=sk-... ./scripts/verify-headers.sh
# Run it from inside the VPC (or through the bastion): the ELB is internal.
set -euo pipefail

BASE="${GATEWAY_URL:-http://127.0.0.1:4000}"
KEY="${LITELLM_API_KEY:-${LITELLM_MASTER_KEY:-}}"
MODEL="${VERIFY_MODEL:-}"
UI_PATH="${VERIFY_UI_PATH:-/ui/}"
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

json_request() {
  curl -s -D "$TMP/h" -o "$TMP/b" -m 60 -X POST "$BASE/v1/chat/completions" \
    -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
    -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}]}" \
    >/dev/null 2>&1 || true
}

header_count() { grep -ci "$1" "$TMP/h" 2>/dev/null || true; }
header_value() { grep -i "^$1:" "$TMP/h" 2>/dev/null | head -1 | cut -d: -f2- | tr -d ' \r' || true; }

echo "gateway: $BASE  model: $MODEL"

# ---------------------------------------------------------------- JSON path
json_request

n_litellm="$(header_count '^x-litellm-')"
n_provider="$(header_count '^llm_provider-')"
call_id="$(header_value 'x-hwc-call-id')"

if [ "${n_litellm:-0}" -gt 0 ]; then
  note "json: no x-litellm-* headers" "FAIL ($n_litellm: $(grep -i '^x-litellm-' "$TMP/h" | cut -d: -f1 | paste -sd, -))"
  fail=1
else
  note "json: no x-litellm-* headers" "ok"
fi

if [ "${n_provider:-0}" -gt 0 ]; then
  note "json: no llm_provider-* headers" "FAIL ($n_provider: $(grep -i '^llm_provider-' "$TMP/h" | cut -d: -f1 | paste -sd, -))"
  fail=1
else
  note "json: no llm_provider-* headers" "ok"
fi

if [ -n "$call_id" ]; then
  note "json: x-hwc-call-id present" "ok ($call_id)"
else
  note "json: x-hwc-call-id present" "FAIL (Lua filter not applied?)"
  fail=1
fi

if [ "$(header_count '^content-type:')" -gt 0 ]; then
  note "json: Content-Type kept" "ok"
else
  note "json: Content-Type kept" "FAIL (framing header dropped)"
  fail=1
fi

# ---------------------------------------------------------------- SSE path
curl -sN -D "$TMP/hs" -o "$TMP/bs" -m 30 -X POST "$BASE/v1/chat/completions" \
  -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
  -d "{\"model\":\"$MODEL\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"count to five\"}]}" \
  >/dev/null 2>&1 || true

if grep -q '^data:' "$TMP/bs"; then
  note "sse: stream delivered" "ok ($(grep -c '^data:' "$TMP/bs") events)"
else
  note "sse: stream delivered" "FAIL (no data: events; allow-list may have dropped Transfer-Encoding)"
  fail=1
fi

if grep -qi '^transfer-encoding: chunked' "$TMP/hs"; then
  note "sse: chunked framing kept" "ok"
else
  note "sse: chunked framing kept" "WARN (no Transfer-Encoding; check with HTTP/2 or the ELB)"
fi

if [ "$(grep -ci '^x-litellm-\|^llm_provider-' "$TMP/hs" || true)" -gt 0 ]; then
  note "sse: no signature headers" "FAIL"
  fail=1
else
  note "sse: no signature headers" "ok"
fi

# ---------------------------------------------------------------- UI path
code="$(curl -s -o /dev/null -m 20 -w '%{http_code}' "$BASE$UI_PATH" || true)"
if [ "$code" = "200" ]; then
  curl -s -D "$TMP/hu" -o /dev/null -m 20 "$BASE$UI_PATH" || true
  if grep -qi '^content-security-policy:' "$TMP/hu"; then
    note "ui: CSP kept on $UI_PATH" "ok"
  else
    note "ui: CSP kept on $UI_PATH" "FAIL (UI-only allow-list missed)"
    fail=1
  fi
else
  note "ui: CSP kept on $UI_PATH" "skipped (HTTP $code)"
fi

if [ "$fail" -ne 0 ]; then
  echo
  echo "response headers:" >&2
  grep -i '^[a-z0-9-]*:' "$TMP/h" | sed 's/^/  /' >&2
  exit 1
fi
echo "all allow-list checks passed"
