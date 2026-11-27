# Gateway verification report — 2026-11-27

End-to-end run on a fresh Huawei Cloud account in `cn-southwest-2`, with
`elb_mode = gateway` (CCE Envoy Gateway add-on), HTTP only, models served by a
local mock. The purpose was to prove the client-visible contract, not provider
quality:

- no `x-litellm-*` response header reaches the client;
- `x-litellm-call-id` is renamed to `x-hwc-call-id`;
- JSON and SSE both work through the internal ELB;
- an error response carries no LiteLLM signature.

## 1. Environment

| Item | Value |
|---|---|
| Region / AZs | `cn-southwest-2`, `cn-southwest-2d` + `-2e` |
| Cluster | CCE `v1.36`, `cce.s2.large`, 3 × `x1.8u.16g`, `overlay_l2` |
| Data | RDS PostgreSQL 16 HA, DCS Redis HA |
| Gateway | CCE add-on `envoy-gateway` `1.0.52`, image `swr.../hwofficial/envoy:v1.37.3_1.0.52` |
| Entry point | internal ELB, private IP `10.0.0.188`, port 80 |
| App | LiteLLM `1.106.3`, 3 replicas, image from SWR |
| Models | `mock-alpha`, `mock-beta`; one local mock Deployment, 200-char answers |
| TLS / ACL | TLS off; the Gateway-created ELB has no listener ACL (see §6) |

## 2. Result

All four contract checks passed.

| Check | Result | Evidence |
|---|---|---|
| Gateway accepted and programmed | PASS | `Programmed=True`, address `10.0.0.188` |
| Model list | PASS | `/v1/models` → `mock-alpha`, `mock-beta` |
| Non-stream completion | PASS | HTTP 200, body 200 chars, `x-hwc-call-id` present |
| Streaming completion | PASS | SSE 10 frames, concatenated body 200 chars |
| No `x-litellm-*` headers | PASS | 0 matches on JSON, SSE, error, and `/ui/` responses |
| Error hygiene | PASS | HTTP 400, body contains no `litellm` string |
| Readiness | PASS | `{"status":"healthy","db":"connected"}` |
| UI route | PASS | `/ui/` HTTP 200, `text/html`, 18,395 bytes |
| Reproducible check | PASS | `tests/mock-llm/verify.sh` → 4 × PASS |

Raw evidence is in `.local/verify/` (gitignored): `gateway.txt`, `svc.txt`,
`readiness.*`, `models.json`, `chat.*`, `stream.*`, `err.*`, `ui.*`,
`verify.out`.

## 3. Evidence

Gateway and Service:

```text
NAME              CLASS           ADDRESS      PROGRAMMED   AGE
litellm-gateway   envoy-gateway   10.0.0.188   True         72m

NAME              TYPE           CLUSTER-IP      EXTERNAL-IP   PORT(S)
litellm-gateway   LoadBalancer   10.247.241.129  10.0.0.188    80:31311/TCP
```

Non-stream response headers (the only custom header is the renamed one):

```text
HTTP/1.1 200 OK
x-hwc-call-id: 00000000-0000-4000-8000-000000000000
```

The same request sent directly to the LiteLLM Service from inside the cluster
shows what the filter has to remove — 21 `x-litellm-*` headers, including the
original call id:

```text
x-litellm-call-id: f4bb4d80-...
x-litellm-model-id: d211efd8...
x-litellm-model-name: openai/mock-alpha
x-litellm-cache-key: 3c3d9ef7...
x-litellm-model-api-base: http://mock-llm.../v1
x-litellm-version: 1.106.3
x-litellm-response-cost-* / x-litellm-key-spend / x-litellm-attempted-* ...
```

Through the ELB only `x-hwc-call-id` remains. Raw capture:
`.local/verify/upstream-headers.txt`.

Streaming response headers:

```text
HTTP/1.1 200 OK
content-type: text/event-stream; charset=utf-8
x-content-type-options: nosniff
x-hwc-call-id: 00000000-0000-4000-8000-000000000000
```

Error response (no signature in body or headers):

```text
HTTP/1.1 400 Bad Request
x-hwc-call-id: 00000000-0000-4000-8000-000000000000

{"error":{"message":"/chat/completions: Invalid model name passed in model=not-a-model. ...","type":"invalid_request_error","param":null,"code":"400"}}
```

## 4. Time actually spent

The run was not a clean single pass; the timings below separate deploy time from
debugging.

| Segment | Wall time | Notes |
|---|---|---|
| `apply-infra` first attempt | 16:57:23 → 17:02:39 (5m16s) | failed at KMS wait; 41 resources already created |
| KMS diagnosis + fix + re-plan | 17:02 → 17:15 (~12m) | added a two-digit random suffix to the key alias |
| `apply-infra` resumed | 17:15:11 → 17:20:40 (5m29s) | created RDS, 3 nodes, add-on, DB; 52 resources total |
| `deploy-app` first attempt | 17:21:30 → 17:21:38 | failed: bastion had no helm |
| Bastion bootstrap / workaround | 17:21 → 17:43 (~22m) | cloud-init downloads from `dl.k8s.io` were ~7–30 KB/s; switched to SSH tunnel + local helm/kubectl |
| Helm install (3 replicas + migration) | ~17:43 → 17:47 (4m) | release created; 3/3 Ready |
| Gateway ELB fixes | 17:47 → 18:01 (~14m) | L4 flavor rejection, then Lua validation fixes |
| Model rollout | 18:16 → 18:56 (~40m) | Redis env crash, fallback YAML crash, two rollbacks |
| Final verification | 19:06 → 19:10 (~4m) | readiness, models, JSON/SSE, error, UI |

The infrastructure itself was created in about **10m45s of Terraform work**
(5m16 + 5m29), interrupted by the KMS issue. The rest of the elapsed time was
defect discovery and Helm recovery, not normal deploy time.

## 5. Defects found and fixed during the run

| Symptom | Root cause | Fix |
|---|---|---|
| KMS `unexpected state '4', wanted target '2, 5'` | previous destroy schedules deletion for 7 days; alias not released | `random_integer.kms_suffix` appended to `key_alias` |
| Gateway `Programmed=False`, controller log `l4_flavor_name/l4_flavor_id must be specified` | Envoy data plane is a TCP Service; CCE validates an L4 flavor | `l4_flavor_name = L4_flavor.elb.pro.max` (elastic), not the Ingress L7 flavor |
| EnvoyExtensionPolicy `Invalid`: `attempt to call a non-function object` | `forEach()` is not in Envoy's Lua header map | `for key, _ in pairs(headers) do` |
| EnvoyExtensionPolicy `Invalid`: 5s timeout | `getAtIndex()` count loop never terminated against the validator | removed; use `pairs(headers)` |
| LiteLLM crash `ValueError: Item 'mock-alpha' is not a dictionary` | `router_settings.fallbacks` rendered as a YAML map | render a list of single-key dicts |
| LiteLLM exit 3, Redis `127.0.0.1:6379` | chart's explicit `env.REDIS_HOST` overrode the Secret | removed the Redis defaults; values come from `existingSecret` |
| Helm `another operation ... in progress` | failed rollout left the release `pending-upgrade` | `helm rollback` to the last deployed revision, then upgrade |

## 6. What remains unverified / caveats

- **No listener ACL on the Gateway ELB.** The CCE Envoy Gateway add-on creates
  the ELB from the `EnvoyProxy` annotation, and the Ingress ACL annotations do
  not apply to it. Access control in this mode is VPC-level only. If the
  customer requires `client_cidrs` to be enforced at the ELB, use Ingress mode,
  or add a security-group/NACL layer in front; this needs a design decision.
- **TLS is off.** The Gateway listener is HTTP/80. TLS on the Gateway API path
  has not been proven.
- **UI verification is an HTML fetch, not an interactive login/screenshot.**
  `/ui/` returned 200 HTML through the ELB; the Admin UI flow was not exercised.
- **Provider routing was not tested.** Both models point at the same mock
  Service; fallback behaviour under a real provider 5xx/429 is still unproven.
- The old KMS key from the previous run remains in the 7-day pending-deletion
  window. It is no longer referenced by Terraform and will disappear on its own.

## 7. Will the next single deployment be faster?

Yes, materially — most of this run's wall time was one-off debugging, and the
fixes above are now in the chart/Terraform.

Estimated clean path (image already in SWR, bastion tooling available):

| Step | Estimate |
|---|---|
| `preflight` + `plan` | 2–3 min |
| `apply-infra` (fresh) | 12–15 min |
| `deploy-app` (migration + 3 replicas) | 4–5 min |
| `gateway` (ELB + Programmed) | 2–3 min |
| mock + models rollout | 3–4 min |
| verification | 1–2 min |
| **Total** | **~24–32 min** |

Compared with ~2h13m from first apply to final verification in this run, the
saving comes from: no KMS retry (~12m), no bastion download wait (~22m), no L4
flavor rejection loop (~14m), and no Redis/fallback rollback cycles (~40m).

Remaining bottleneck: **bastion bootstrap**. `cloud-init` pulls kubectl from
`dl.k8s.io` at ~17 KB/s; helm is now fetched from the Huawei Cloud mirror
(17 MB in 0.66 s in this region). To remove the kubectl wait, build a private
IMS image with `/usr/local/bin/kubectl` and `/usr/local/bin/helm` and set
`bastion_image_name`; the bootstrap skips both downloads when the commands are
present. That is the recommended path for a repeatable customer deployment.
Keeping the operator-side SSH tunnel + local tools also works, but makes the
operator laptop part of the deploy path and is not the handoff model.

`apply-infra` is otherwise dominated by CCE cluster creation (~5 min), 3 nodes
(~4–5 min) and RDS HA (~5 min), which run in parallel where dependencies allow.
