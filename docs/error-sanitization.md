# Removing the LiteLLM signature from responses

Callers of this gateway are other teams' applications. They log `error.message`,
they sometimes show it to their own users, and one of them will eventually ask
why a 400 says `litellm.BadRequestError: OpenAIException`. This page describes
what leaks, why the obvious fix does not work, and the two patches that do.

Enable it with `errorShield.enabled=true` in the chart values. It is off by
default because it patches internals of the pinned image — see
[Limitations](#limitations).

## What leaks (measured on 1.106.3)

Request: 11 images in one prompt, upstream returns the OpenAI 400.

Before:

```http
HTTP/1.1 400 Bad Request
x-litellm-call-id: 9f1c...
x-litellm-response-cost: 0
x-litellm-key-spend: 0.0
x-litellm-timeout: 6000.0
```

```json
{"error":{"message":"litellm.BadRequestError: OpenAIException - At most 10 image(s) may be provided in one prompt. (parameter=image)\n\nLiteLLM: model group 'gpt-4o-mini' failed with the error above. No fallback was attempted.","type":"invalid_request_error","param":"image","code":"400"}}
```

After:

```http
HTTP/1.1 400 Bad Request
x-request-id: 9f1c...
```

```json
{"error":{"message":"upstream_error - At most 10 image(s) may be provided in one prompt. (parameter=image)","type":"invalid_request_error","param":"image","code":"400"}}
```

Three separate leaks, which is why one regex is not enough:

| Leak | Where it comes from |
|---|---|
| `litellm.<Class>:` prefix on every message | `litellm/exceptions.py`, each exception sets `self.message = f"litellm.X: {message}"` |
| Provider SDK class names (`OpenAIException`, `APIConnectionError`) and the routing footer (`LiteLLM: model group ... Retried: 2 times`) | exception text propagated through the router |
| `x-litellm-*` response headers, including `x-litellm-model-api-base` (internal upstream URL) and `x-litellm-version` | `ProxyBaseLLMRequestProcessing.get_custom_headers` |

## Why a CustomLogger failure hook does not work

The documented extension point is:

```python
class Sanitizer(CustomLogger):
    async def async_post_call_failure_hook(self, request_data, original_exception, user_api_key_dict=None, **kwargs):
        raise ProxyException(message=clean, type="invalid_request_error", param=None, code=400)
```

It is called, and it is called *non-blocking*. Raising inside it produces this
in the proxy log while the client still receives the original message:

```
[Non-Blocking] Error in async_post_call_failure_hook callback: ...
```

So the hook is useful for metrics and alerting, not for rewriting a response.

## The two patches

`charts/litellm/files/error_shield.py`, mounted at `/app/callbacks` and imported
through `litellm_settings.callbacks: error_shield.handler` (the callback entry
exists only to force the import at config load, before the first request).

1. **`ProxyException.__init__`** — every client-facing error body is constructed
   from a `ProxyException`, so scrubbing its message keeps the status code and
   the OpenAI-shaped envelope while removing the prefix, the class names and the
   footer.
2. **`ProxyBaseLLMRequestProcessing.get_custom_headers`** — the single place the
   `x-litellm-*` block is assembled. The patch returns only `x-request-id`,
   carrying the same call id so a client report can still be joined to the LTS
   line.

Server-side logging is untouched: the full exception is written to the log
before the payload is built.

## Verifying

`scripts/verify-error-shield.sh` drives the gateway through the bastion and
asserts three things: no `x-litellm-*` header, no `litellm.` prefix, and a
non-empty error message. Run it after `deploy-app` when the flag is on:

```bash
./scripts/deploy.sh verify          # baseline: the gateway answers
./scripts/verify-error-shield.sh    # signature: gone
```

The script sends a deliberately invalid request and the 11-image request, so a
missing sanitizer fails loudly instead of being noticed by a customer.

## Limitations

- **Version pinning.** The module patches two internals. Re-run the verification
  after every LiteLLM upgrade; if a patch stops applying, the module logs
  `error_shield: patch failed; responses stay unsanitised` and the gateway keeps
  serving. That trade — availability over sanitisation — is deliberate; the
  script above is what turns it into a CI failure.
- **`/v1/messages`** answers with the Anthropic error envelope and does not carry
  the LiteLLM prefix, so it is unaffected either way. It does echo raw Python
  exception text for malformed bodies (`string indices must be integers`), which
  this module does not rewrite.
- **Mid-stream failures** (an error event inside an SSE response) are emitted
  after the status line and are not covered by the `ProxyException` patch.
- The patch removes `x-litellm-model-api-base`, which is a small security win:
  that header named the internal upstream endpoint.

## Rollback

Set `errorShield.enabled=false` and redeploy the chart; nothing else changes.
