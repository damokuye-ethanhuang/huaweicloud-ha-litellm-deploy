#!/usr/bin/env bash
# Converge the Gateway API entry point and prove it serves.
#
# The Ingress path needs a delete-and-recreate stage because
# kubernetes.io/elb.autocreate is immutable. A Gateway has no such annotation:
# the CCE Envoy Gateway add-on reconciles the ELB from the Gateway spec, so this
# stage is a readiness gate, not a rewrite. It waits for the Gateway to be
# Programmed, reads the ELB private IP from the Gateway status, and proves that
# readiness answers through it -- the same acceptance test as the Ingress path.
#
# Usage:
#   ./scripts/deploy.sh gateway              # wait, then prove it serves
#   ./scripts/gateway-apply.sh --check       # report drift, change nothing
#
# Exit codes: 0 converged and serving, 1 converge failed, 2 drift found (--check).
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

REPO="$(repo_root)"
NAMESPACE="${NAMESPACE:-litellm}"
BUNDLE_DIR="${BUNDLE_DIR:-$OUT_DIR/bastion}"
CHECK_ONLY=0
[ "${1:-}" = "--check" ] && CHECK_ONLY=1

remote() { "$REPO/scripts/remote-deploy.sh" exec "$@"; }

main() {
  require terraform python3

  [ -f "$BUNDLE_DIR/values.yaml" ] || die "no rendered bundle at $BUNDLE_DIR; run ./scripts/deploy.sh deploy-app first"

  # The bundle is the same values file helm consumes, so the stage can never
  # disagree with what was deployed.
  local enabled tls whitelist
  read -r enabled tls whitelist < <(python3 - "$BUNDLE_DIR/values.yaml" <<'PY'
import sys, yaml
v = yaml.safe_load(open(sys.argv[1], encoding="utf-8")) or {}
g = v.get("gateway") or {}
print(
    "1" if g.get("enabled") else "0",
    "1" if (g.get("tls") or {}).get("enabled") else "0",
    "1" if (g.get("responseHeaderWhitelist") or {}).get("enabled") else "0",
)
PY
)
  [ "$enabled" = "1" ] || die "bundle has gateway.enabled=false: this deployment uses the Ingress path (run ./scripts/deploy.sh ingress)"

  # 1. The add-on is a cluster prerequisite, not something the chart can fix.
  if ! remote "kubectl get gatewayclass envoy-gateway -o name" >/dev/null 2>&1; then
    die "GatewayClass 'envoy-gateway' not found: Terraform installs the add-on when elb_mode = gateway; check huaweicloud_cce_addon.envoy_gateway in the state and re-run apply-infra"
  fi

  # 2. The Gateway itself is rendered by the chart, i.e. created by deploy-app.
  local gw
  gw="$(remote "kubectl -n $NAMESPACE get gateway -o jsonpath='{.items[0].metadata.name}'" 2>/dev/null || true)"
  [ -n "$gw" ] || die "no Gateway in namespace $NAMESPACE: run ./scripts/deploy.sh deploy-app with gateway.enabled=true"

  # 3. Catch the unreachable upstream image before the Programmed wait. The
  #    CCE add-on defaults Envoy to docker.io/envoyproxy/envoy, which these
  #    nodes cannot pull; the chart must set gateway.envoyProxy.envoyImage.
  local envoy_image
  envoy_image="$(remote "kubectl -n $NAMESPACE get deployment $gw \
    -o jsonpath='{.spec.template.spec.containers[?(@.name==\"envoy\")].image}'" 2>/dev/null || true)"
  case "$envoy_image" in
    docker.io/* | ghcr.io/*)
      die "Envoy data plane image is $envoy_image; nodes have no public egress. Set gateway.envoyProxy.envoyImage (Terraform output gateway_envoy_image) and redeploy."
      ;;
  esac

  if [ "$CHECK_ONLY" != "1" ] && [ -n "$envoy_image" ]; then
    log "waiting for Envoy data plane deployment/$gw ($envoy_image)"
    if ! remote "kubectl -n $NAMESPACE rollout status deployment/$gw --timeout=300s" >/dev/null 2>&1; then
      remote "kubectl -n $NAMESPACE get pods -l gateway.envoyproxy.io/owning-gateway-name=$gw -o wide" || true
      die "Envoy data plane deployment/$gw is not ready; check ImagePullBackOff/events and the add-on logs"
    fi
  fi

  # 4. Wait for the add-on to finish the ELB and its listener. Programmed=True
  #    is the controller's own statement that the data plane is wired.
  if [ "$CHECK_ONLY" = "1" ]; then
    if ! remote "kubectl -n $NAMESPACE wait --for=condition=Programmed gateway/$gw --timeout=5s" >/dev/null 2>&1; then
      warn "Gateway $gw is not Programmed (drift): re-run without --check to converge"
      exit 2
    fi
  else
    log "waiting for Gateway $gw to be Programmed"
    remote "kubectl -n $NAMESPACE wait --for=condition=Programmed gateway/$gw --timeout=600s" >/dev/null 2>&1 \
      || {
        remote "kubectl -n $NAMESPACE describe gateway $gw | tail -20" || true
        die "Gateway $gw is not Programmed after 10 minutes; check the EnvoyProxy annotation (internal ELB subnets), ELB quota and the add-on logs"
      }
  fi

  # 4. The ELB private IP lives on the Gateway status; Terraform never sees it.
  local elb_ip
  elb_ip="$(remote "kubectl -n $NAMESPACE get gateway $gw -o jsonpath='{.status.addresses[0].value}'" 2>/dev/null || true)"
  [ -n "$elb_ip" ] || die "Gateway $gw reports no address; check the add-on logs and 'kubectl -n $NAMESPACE describe gateway $gw'"

  # 5. Same acceptance test as ingress-apply.sh: a readiness probe through the
  #    ELB private IP, because an empty pool accepts and then hangs up.
  local scheme=http
  [ "$tls" = "1" ] && scheme=https
  log "readiness through the ELB private IP: $scheme://$elb_ip/health/readiness"
  remote "curl -sf -m 15 '$scheme://$elb_ip/health/readiness'" >/dev/null \
    || die "readiness failed through $elb_ip: the ELB listener is up but no backend answered. Check 'kubectl -n $NAMESPACE get httproute,gateway' and docs/troubleshooting.md"
  ok "serving through $elb_ip"

  if [ "$whitelist" = "1" ]; then
    if remote "kubectl -n $NAMESPACE get envoyextensionpolicy" >/dev/null 2>&1; then
      ok "response-header allow-list present"
    else
      warn "gateway.responseHeaderWhitelist.enabled=true but no EnvoyExtensionPolicy found: response headers are not sanitised"
    fi
  fi

  echo "$elb_ip"
}

main "$@"
