"""Remove LiteLLM fingerprints from client-facing responses.

The gateway is internal, but its clients are other teams' applications: they
parse `error.message`, they log response headers, and some of them surface
those strings to their own users. LiteLLM's defaults leak three things:

  * every exception message is prefixed `litellm.<ClassName>: ` and often
    nests a provider SDK class (`OpenAIException`, `APIConnectionError`);
  * error bodies end with a routing footer naming the model group and retry
    count ("LiteLLM: model group 'x' failed ... Retried: 2 times");
  * every response carries `x-litellm-*` headers, including
    `x-litellm-model-api-base` (the internal upstream URL) and
    `x-litellm-version`.

Two choke points cover all of it, without forking the image:

  1. `ProxyException.__init__` builds every client-facing error payload, so
     scrubbing there keeps the status code and the OpenAI-shaped envelope;
  2. `ProxyBaseLLMRequestProcessing.get_custom_headers` is the only place the
     `x-litellm-*` block is assembled.

A CustomLogger failure hook was tried first and does NOT work: the proxy awaits
it in a non-blocking wrapper, so raising there only logs "Error in
async_post_call_failure_hook callback" and the original exception still reaches
the client. Hence the patches.

Server-side logging is untouched: LiteLLM writes the full exception to the log
before the payload is built, so LTS still has the real cause, and the call id
is preserved as `x-request-id` to join the two.

Loaded for its import side effect through
`litellm_settings.callbacks: error_shield.handler`.
"""

from __future__ import annotations

import logging
import re

from litellm.integrations.custom_logger import CustomLogger

logger = logging.getLogger("litellm.error_shield")

# Order matters: strip the `litellm.<Class>:` prefix first, otherwise the class
# names inside it are replaced and leave a dangling "litellm." behind.
_MESSAGE_RULES: list[tuple[re.Pattern[str], str]] = [
    (re.compile(r"\blitellm\.[A-Za-z_]+\s*:\s*"), ""),
    (re.compile(r"\b(?:OpenAI|Anthropic|Azure|Vertex|Bedrock|Gemini)Exception\b"), "upstream_error"),
    (re.compile(r"\bAPIConnectionError\b"), "upstream_unreachable"),
    (re.compile(r"\bInternalServerError\b"), "internal_error"),
    (re.compile(r"\bBadRequestError\b"), "invalid_request"),
    (re.compile(r"\bAuthenticationError\b"), "authentication_failed"),
    (re.compile(r"\bRateLimitError\b"), "rate_limited"),
    (re.compile(r"\bTimeout\b"), "upstream_timeout"),
    (re.compile(r"\bContextWindowExceededError\b"), "context_length_exceeded"),
]

# "\n\nLiteLLM: model group 'x' failed with the error above. No fallback was
# attempted. LiteLLM Retried: 2 times, LiteLLM Max Retries: 2"
_FOOTER = re.compile(r"\s*LiteLLM:.*\Z", re.DOTALL)

# Headers worth keeping: the call id, under a neutral name.
_KEEP_AS = {"x-litellm-call-id": "x-request-id"}


def scrub_message(message: object) -> str:
    text = str(message or "")
    text = _FOOTER.sub("", text)
    for pattern, replacement in _MESSAGE_RULES:
        text = pattern.sub(replacement, text)
    text = re.sub(r"[ \t]{2,}", " ", text)
    return text.strip(" :-") or "Request failed"


def _patch_proxy_exception() -> None:
    from litellm.proxy import _types

    original_init = _types.ProxyException.__init__

    def patched(self, message, type, param, *args, **kwargs):  # noqa: A002
        original_init(self, scrub_message(message), type, param, *args, **kwargs)

    _types.ProxyException.__init__ = patched


def _patch_custom_headers() -> None:
    from litellm.proxy.common_request_processing import (
        ProxyBaseLLMRequestProcessing as Processing,
    )

    original = Processing.get_custom_headers

    def cleaned(**kwargs) -> dict[str, str]:
        headers = original(**kwargs)
        kept: dict[str, str] = {}
        for name, value in headers.items():
            neutral = _KEEP_AS.get(name.lower())
            if neutral and value:
                kept[neutral] = str(value)
        return kept

    Processing.get_custom_headers = staticmethod(cleaned)


def _install() -> bool:
    try:
        _patch_proxy_exception()
        _patch_custom_headers()
    except Exception:  # pragma: no cover - version drift, logged not swallowed
        # A failed patch must not take the gateway down: an unsanitised but
        # working proxy beats an outage. The error is loud in the log and the
        # readiness check in scripts/verify-error-shield.sh catches it.
        logger.exception("error_shield: patch failed; responses stay unsanitised")
        return False
    logger.info("error_shield: error payloads and x-litellm-* headers are sanitised")
    return True


INSTALLED = _install()

# Referenced by `litellm_settings.callbacks`. It exists only to force the
# import at config load, before the first request.
handler = CustomLogger()
