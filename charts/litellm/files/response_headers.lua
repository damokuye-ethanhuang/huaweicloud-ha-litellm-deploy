-- Response-header allow-list for the LiteLLM gateway (Envoy Lua filter).
--
-- The gateway's callers are other teams' applications, so the response must
-- carry no gateway signature: every x-litellm-* header, every llm_provider-*
-- header proxied from the upstream, and the x-litellm-model-api-base value
-- (an internal URL) are dropped. The one header worth keeping -- the request
-- correlation id -- is renamed in place.
--
-- A deny-list would rot: LiteLLM and the upstream add headers between
-- releases, and each new one would leak until somebody notices. An allow-list
-- fails closed by construction.
--
-- Applied by templates/envoyextensionpolicy.yaml through an
-- EnvoyExtensionPolicy attached to the Gateway. See docs/error-sanitization.md.

-- Correlation id: input name from LiteLLM, output name for our callers.
-- If errorShield.enabled is also set, the app-side patch has already renamed
-- the input to x-request-id, so fall back to that.
local CALL_ID_IN = "x-litellm-call-id"
local CALL_ID_OUT = "x-hwc-call-id"
local CALL_ID_FALLBACK = "x-request-id"

-- Protocol headers that carry meaning for the response itself. Dropping any of
-- these breaks callers: Content-Length/Transfer-Encoding frame the body (SSE is
-- chunked), Content-Encoding keeps gzip decodable, Location keeps redirects
-- working, Retry-After is what a 429 client needs.
local KEEP = {
  ["content-type"] = true,
  ["content-length"] = true,
  ["transfer-encoding"] = true,
  ["connection"] = true,
  ["content-encoding"] = true,
  ["date"] = true,
  ["cache-control"] = true,
  ["etag"] = true,
  ["last-modified"] = true,
  ["vary"] = true,
  ["location"] = true,
  ["retry-after"] = true,
  ["www-authenticate"] = true,
  ["x-content-type-options"] = true,
}

-- Browser-only headers. The JSON API never needs a cookie or clickjacking
-- protection; the LiteLLM UI does, so keep them on the UI paths only.
local KEEP_UI = {
  ["set-cookie"] = true,
  ["x-frame-options"] = true,
  ["content-security-policy"] = true,
}

-- CORS headers stay on every path: a browser client that cannot read the
-- response would otherwise see a network error.
local KEEP_CORS = {
  ["access-control-allow-origin"] = true,
  ["access-control-allow-credentials"] = true,
  ["access-control-allow-methods"] = true,
  ["access-control-allow-headers"] = true,
  ["access-control-expose-headers"] = true,
  ["access-control-max-age"] = true,
}

local function is_ui_path(path)
  return path == "/ui" or path:sub(1, 4) == "/ui/"
      or path == "/login" or path:sub(1, 5) == "/sso/"
end

-- /metrics is for the in-cluster scraper (dedicated port, see values.metrics),
-- never for callers. LiteLLM already requires a key for it on the API port;
-- refusing it here as well keeps a leaked or low-privilege virtual key from
-- reading other teams' spend and model metadata through the ELB.
local function is_metrics_path(path)
  local p = string.lower(path)
  return p == "/metrics" or p:sub(1, 9) == "/metrics/" or p:sub(1, 9) == "/metrics?"
end

function envoy_on_request(handle)
  local path = handle:headers():get(":path") or ""
  if is_metrics_path(path) then
    handle:respond({[":status"] = "404", ["content-type"] = "application/json"},
      '{"error":{"message":"Not Found","type":"not_found","code":"404"}}')
  end
end

function envoy_on_response(handle)
  local headers = handle:headers()

  -- :path lives on the request, not on the response. A failure here must not
  -- break the response: default to the strict (API) allow-list.
  local path = ""
  local ok, req = pcall(function() return handle:streamInfo():requestHeaders() end)
  if ok and req then
    path = req:get(":path") or ""
  end
  local ui = is_ui_path(path)

  local call_id = headers:get(CALL_ID_IN)
  if not call_id or call_id == "" then
    call_id = headers:get(CALL_ID_FALLBACK)
  end

  local drop = {}
  -- Envoy's Lua header map supports pairs(headers) (documented __pairs); it has
  -- no forEach() and size() is not a callable. Using either makes policy
  -- validation fail and Envoy Gateway turns every route into a 500.
  for key, _ in pairs(headers) do
    local name = string.lower(key)
    if name:sub(1, 1) ~= ":" then
      if name == CALL_ID_IN or name == CALL_ID_OUT or name == CALL_ID_FALLBACK then
        drop[#drop + 1] = key -- drop originals, re-add under the new name
      elseif not (KEEP[name] or KEEP_CORS[name] or (ui and KEEP_UI[name])) then
        drop[#drop + 1] = key
      end
    end
  end

  for i = 1, #drop do
    headers:remove(drop[i])
  end
  if call_id and call_id ~= "" then
    headers:add(CALL_ID_OUT, call_id)
  end
end
