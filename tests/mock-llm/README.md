# Mock upstream for gateway verification

Two OpenAI-compatible models that return a fixed **200-character** answer, in
both JSON and SSE. The text differs per model, so a response proves which model
answered. The server is stdlib-only and runs on the LiteLLM image already
mirrored to SWR: no extra image build, no public egress.

Use it when verifying the Envoy Gateway header contract:

- no `x-litellm-*` response header reaches the client
- `x-litellm-call-id` is renamed to `x-hwc-call-id`
- JSON and streaming both work end to end through the internal ELB

## 1. Deploy the mock

```bash
export KUBECONFIG=/path/to/kubeconfig          # bastion or SSH tunnel
./tests/mock-llm/apply.sh                       # resolves image from Terraform
```

If Terraform outputs are not available, pass the image explicitly:

```bash
MOCK_IMAGE=swr.cn-southwest-2.myhuaweicloud.com/<org>/litellm:<tag> \
  ./tests/mock-llm/apply.sh
```

The mock is a Deployment + Service in the `litellm` namespace; it reuses the
`swr-cred` pull secret created by `deploy-app`.

## 2. Load the two models

```bash
cp models.yaml .local/models.before-mock.yaml
cp tests/mock-llm/models.mock.yaml models.yaml
./scripts/deploy.sh models --apply
```

The model `api_base` is the in-cluster Service:

```text
http://mock-llm.litellm.svc.cluster.local:8000/v1
```

`MOCK_LLM_KEY` must exist in `$LITELLM_DEPLOY_HOME/secrets/app.env`:

```text
MOCK_LLM_KEY=sk-mock
```

## 3. Verify through the ELB

The ELB has a private address only. From a host that can reach the VPC, or over
an SSH tunnel through the bastion:

```bash
export LITELLM_MASTER_KEY="$(terraform -chdir=terraform/examples/cce-ha \
  output -json app_env | jq -r .LITELLM_MASTER_KEY)"
./tests/mock-llm/verify.sh http://<elb-private-ip>:80
```

Expected:

```text
PASS  no x-litellm-* on JSON, SSE, or error responses
PASS  x-litellm-call-id -> x-hwc-call-id on all three
PASS  JSON body 200 chars, SSE body 200 chars
PASS  error body carries no LiteLLM signature
```

## 4. Restore the model list

```bash
cp .local/models.before-mock.yaml models.yaml
./scripts/deploy.sh models --apply
```

## Files

| File | Purpose |
|---|---|
| `mock_llm.py` | stdlib HTTP server; `/v1/chat/completions`, `/v1/models`, `/health`; JSON and SSE |
| `manifests.yaml` | Deployment + Service; `__IMAGE__` is substituted by `apply.sh` |
| `models.mock.yaml` | the two model entries and the mutual fallback pair |
| `verify.sh` | header/body assertions against a running gateway |
