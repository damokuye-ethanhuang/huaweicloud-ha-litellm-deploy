#!/usr/bin/env python3
"""OpenAI-compatible mock upstream for gateway verification.

Two models, exactly 200 characters each, JSON and SSE. No dependencies: it runs
on the LiteLLM image's own python, so nothing has to be mirrored to SWR.

    python3 mock_llm.py 8000
    curl -s localhost:8000/v1/chat/completions -d '{"model":"mock-alpha"}'
"""

from __future__ import annotations

import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PREFIX_A = "【mock-alpha】"
PREFIX_B = "【mock-beta】"
SEED_A = (
    "这是用于验证 LiteLLM 网关响应头过滤、x-hwc-call-id 重命名与流式传输的固定文本。"
    "The quick brown fox jumps over the lazy dog. "
)
SEED_B = (
    "这是第二个模型，用于验证多模型路由、fallback 与流式传输的固定文本。"
    "Pack my box with five dozen liquor jugs. "
)


def fixed(prefix: str, seed: str) -> str:
    """Exactly 200 characters, deterministic for both models."""
    text = (prefix + seed * 8)[:200]
    return text + "。" * (200 - len(text))


MODELS = {"mock-alpha": fixed(PREFIX_A, SEED_A), "mock-beta": fixed(PREFIX_B, SEED_B)}
assert all(len(v) == 200 for v in MODELS.values()), {k: len(v) for k, v in MODELS.items()}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:  # keep the pod log quiet
        pass

    def _json(self, code: int, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:  # noqa: N802 - http.server API
        path = self.path.split("?", 1)[0].rstrip("/")
        if path in ("/health", "/healthz", "/"):
            self._json(200, {"status": "ok", "models": sorted(MODELS)})
        elif path in ("/v1/models", "/models"):
            self._json(
                200,
                {
                    "object": "list",
                    "data": [
                        {"id": name, "object": "model", "created": 0, "owned_by": "mock"}
                        for name in sorted(MODELS)
                    ],
                },
            )
        else:
            self._json(404, {"error": {"message": f"no route {path}", "type": "not_found"}})

    def do_POST(self) -> None:  # noqa: N802 - http.server API
        path = self.path.split("?", 1)[0].rstrip("/")
        if path not in ("/v1/chat/completions", "/chat/completions"):
            self._json(404, {"error": {"message": f"no route {path}", "type": "not_found"}})
            return
        try:
            length = int(self.headers.get("Content-Length") or 0)
            request = json.loads(self.rfile.read(length) or b"{}")
        except (ValueError, json.JSONDecodeError):
            self._json(400, {"error": {"message": "invalid json", "type": "invalid_request_error"}})
            return

        model = str(request.get("model") or "mock-alpha").split("/")[-1]
        if model not in MODELS:
            self._json(
                404,
                {
                    "error": {
                        "message": f"model {model!r} not found; try mock-alpha or mock-beta",
                        "type": "invalid_request_error",
                        "code": "model_not_found",
                    }
                },
            )
            return

        text = MODELS[model]
        created = int(time.time())
        completion_id = f"chatcmpl-mock-{model}"
        usage = {"prompt_tokens": 8, "completion_tokens": len(text), "total_tokens": len(text) + 8}

        if request.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()
            for index, start in enumerate(range(0, len(text), 25)):
                chunk = text[start : start + 25]
                delta = {"role": "assistant", "content": chunk} if index == 0 else {"content": chunk}
                event = {
                    "id": completion_id,
                    "object": "chat.completion.chunk",
                    "created": created,
                    "model": model,
                    "choices": [{"index": 0, "delta": delta, "finish_reason": None}],
                }
                self.wfile.write(f"data: {json.dumps(event, ensure_ascii=False)}\n\n".encode())
                self.wfile.flush()
                time.sleep(0.01)
            final = {
                "id": completion_id,
                "object": "chat.completion.chunk",
                "created": created,
                "model": model,
                "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                "usage": usage,
            }
            self.wfile.write(f"data: {json.dumps(final, ensure_ascii=False)}\n\n".encode())
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            return

        self._json(
            200,
            {
                "id": completion_id,
                "object": "chat.completion",
                "created": created,
                "model": model,
                "choices": [
                    {
                        "index": 0,
                        "message": {"role": "assistant", "content": text},
                        "finish_reason": "stop",
                    }
                ],
                "usage": usage,
            },
        )


def main() -> None:
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8000
    server = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    print(f"mock-llm listening on :{port}; models={sorted(MODELS)}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
