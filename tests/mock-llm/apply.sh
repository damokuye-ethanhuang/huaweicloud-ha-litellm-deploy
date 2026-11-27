#!/usr/bin/env bash
# Deploy the two-model mock upstream used by the gateway verification.
#
# The mock reuses the LiteLLM image already mirrored to SWR, so it needs no
# extra build and no public egress. Run it with a kubeconfig that can reach the
# cluster (the operator bastion or an SSH tunnel to the CCE API).
#
#   ./tests/mock-llm/apply.sh
#   MOCK_IMAGE=swr.<region>.myhuaweicloud.com/<org>/litellm:<tag> ./tests/mock-llm/apply.sh
set -euo pipefail
cd "$(dirname "$0")"

REPO_ROOT="$(cd ../.. && pwd)"
NAMESPACE="${NAMESPACE:-litellm}"
KUBECTL="${KUBECTL:-kubectl}"
IMAGE="${MOCK_IMAGE:-}"

if [ -z "$IMAGE" ]; then
  IMAGE="$(terraform -chdir="$REPO_ROOT/terraform/examples/cce-ha" output -raw litellm_image)"
fi
[ -n "$IMAGE" ] || { echo "could not resolve litellm_image; set MOCK_IMAGE" >&2; exit 1; }

$KUBECTL -n "$NAMESPACE" create configmap mock-llm \
  --from-file=mock_llm.py --dry-run=client -o yaml | $KUBECTL apply -f - >/dev/null
sed "s|__IMAGE__|${IMAGE}|g" manifests.yaml | $KUBECTL apply -f -
$KUBECTL -n "$NAMESPACE" rollout status deploy/mock-llm --timeout=180s
