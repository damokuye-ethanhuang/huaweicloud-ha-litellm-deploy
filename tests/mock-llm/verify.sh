#!/usr/bin/env bash
# Verify the client-visible contract through the Envoy Gateway ELB:
#   - no x-litellm-* response header survives
#   - x-litellm-call-id is renamed to x-hwc-call-id
#   - JSON and SSE both return the mock's 200-character body
#   - an error response carries no LiteLLM signature
#
# Usage:
#   export LITELLM_MASTER_KEY=sk-...
#   ./tests/mock-llm/verify.sh http://127.0.0.1:18080
set -euo pipefail
cd "$(dirname "$0")"

BASE="${1:-http://127.0.0.1:18080}"
KEY="${LITELLM_MASTER_KEY:?export LITELLM_MASTER_KEY before running}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

curl -sS -m 20 -D "$TMP/chat.h" \
  -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
  -d '{"model":"mock-alpha","messages":[{"role":"user","content":"hi"}]}' \
  "$BASE/v1/chat/completions" -o "$TMP/chat.json"

curl -sSN -m 25 -D "$TMP/stream.h" \
  -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
  -d '{"model":"mock-beta","messages":[{"role":"user","content":"hi"}],"stream":true}' \
  "$BASE/v1/chat/completions" -o "$TMP/stream.txt"

curl -sS -m 20 -D "$TMP/err.h" \
  -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
  -d '{"model":"not-a-model","messages":[{"role":"user","content":"hi"}]}' \
  "$BASE/v1/chat/completions" -o "$TMP/err.json"

python3 - "$TMP" <<'PY'
import json, pathlib, sys
tmp = pathlib.Path(sys.argv[1])
def headers(name):
    return [line.lower() for line in (tmp / name).read_text(errors="replace").splitlines() if ":" in line]
def assert_clean(name):
    hs = headers(name)
    assert not any(h.startswith("x-litellm-") for h in hs), f"{name}: x-litellm-* leaked"
    assert any(h.startswith("x-hwc-call-id:") for h in hs), f"{name}: x-hwc-call-id missing"
chat = json.loads((tmp / "chat.json").read_text())
assert len(chat["choices"][0]["message"]["content"]) == 200, "non-stream body is not 200 chars"
parts = []
for line in (tmp / "stream.txt").read_text(errors="replace").splitlines():
    if line.startswith("data: ") and "[DONE]" not in line:
        parts.append(json.loads(line[6:])["choices"][0]["delta"].get("content") or "")
assert len("".join(parts)) == 200, "stream body is not 200 chars"
err = (tmp / "err.json").read_text().lower()
assert "litellm" not in err, "LiteLLM signature in error body"
for name in ("chat.h", "stream.h", "err.h"):
    assert_clean(name)
print("PASS  no x-litellm-* on JSON, SSE, or error responses")
print("PASS  x-litellm-call-id -> x-hwc-call-id on all three")
print("PASS  JSON body 200 chars, SSE body 200 chars")
print("PASS  error body carries no LiteLLM signature")
PY
