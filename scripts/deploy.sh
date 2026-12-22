#!/usr/bin/env bash
# Stage-driven deployment entry point.
#
#   ./scripts/deploy.sh                 # preflight -> plan (stops before apply)
#   ./scripts/deploy.sh setup          # install missing tools, then host-check
#   ./scripts/deploy.sh host-check     # local OS/WSL, toolchain, disk, credentials
#   ./scripts/deploy.sh preflight
#   ./scripts/deploy.sh plan
#   ./scripts/deploy.sh apply-infra
#   ./scripts/deploy.sh apply-stream      # same apply, live per-resource progress
#   ./scripts/deploy.sh deploy-app
#   ./scripts/deploy.sh verify
#   ./scripts/deploy.sh ingress         # converge the CCE ELB Ingress (immutable annotations)
#   ./scripts/deploy.sh gateway         # wait for the Gateway API entry point, prove it serves
#   CONFIRM=yes ./scripts/deploy.sh elb-logs  # ingress mode: bind the Ingress ELB access log to LTS
#   ./scripts/deploy.sh verify-ui       # HTML + screenshot proof through the bastion
#   ./scripts/deploy.sh models --check  # phase 3: diff models.yaml against what is applied
#   ./scripts/deploy.sh models --apply  # phase 3: render models + fallbacks, roll the pods
#   ./scripts/deploy.sh models --rollback   # re-apply the previous snapshot
#   CONFIRM=yes ./scripts/deploy.sh seal    # remove the bastion EIP: no public IP left
#   CONFIRM=yes ./scripts/deploy.sh unseal  # re-create it for maintenance (new address)
#   ./scripts/deploy.sh all             # everything, apply included
#
# Remote execution (laptop outside the VPC: the cluster API and the ELB private IP are
# both unreachable, only the bastion is):
#
#   ./scripts/deploy.sh --remote deploy-app   # bundle + upload + helm on the bastion
#   ./scripts/deploy.sh --remote verify       # smoke test on the bastion
#   ./scripts/deploy.sh --remote all          # bundle + upload + deploy-app + verify
#
# Every stage is idempotent and can be re-run on its own after a failure.
# All parameters come from deploy-inputs.yaml via preflight; nothing is typed
# twice. Secrets never pass through this script's arguments.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

REPO="$(repo_root)"
load_credentials
TF_DIR="$REPO/terraform/examples/cce-ha"
REMOTE=0
STAGE=""
BASTION_PREPARE=0
MODELS_ACTION="${MODELS_ACTION:---check}"
for arg in "$@"; do
  case "$arg" in
    --remote) REMOTE=1 ;;
    --prepare) BASTION_PREPARE=1 ;;
    --check | --apply | --rollback) MODELS_ACTION="$arg" ;;
    -*) die "unknown flag: $arg" ;;
    *) STAGE="$arg" ;;
  esac
done
STAGE="${STAGE:-plan}"
if [ "$BASTION_PREPARE" = "1" ] && [ "$STAGE" != "bastion-check" ]; then
  die "--prepare only applies to bastion-check (got '$STAGE')"
fi
# setup/host-check must work before the runtime home exists (for example on a
# fresh machine where $HOME is not writable yet); setup creates it after the
# host check passes. Every cloud stage needs it.
if [ "$STAGE" != "host-check" ] && [ "$STAGE" != "setup" ]; then
  ensure_runtime_dirs
fi
KUBECONFIG_FILE="${KUBECONFIG_FILE:-$HOME/.kube/litellm-gateway.yaml}"
export KUBECONFIG="$KUBECONFIG_FILE"

resolve_cce_version() {
  # CCE retires versions and wants an exact patch; resolve it per run instead of
  # pinning a value that goes stale. Skipped silently without credentials.
  local py=""
  for candidate in "$REPO/.venv-sdk/bin/python" python3; do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import huaweicloudsdkcce' >/dev/null 2>&1; then
      py="$candidate"
      break
    fi
  done
  [ -n "$py" ] || return 0
  if [ -z "${HW_ACCESS_KEY:-}" ] && [ ! -f "$SECRETS_DIR/hw.env" ] && [ ! -f "$HOME/.huaweicloud/credentials" ]; then
    return 0
  fi
  log "resolving the CCE version currently supported in this region"
  "$py" "$REPO/scripts/resolve-cce-version.py" || warn "could not resolve the CCE version; keeping the current value"
}

resolve_az() {
  # az_policy=auto: ask the region which AZs are live and which of them offer the
  # node flavor, then rewrite az_list. Only the resolved list reaches Terraform,
  # because huaweicloud_availability_zones has no filter argument to express a
  # preference. az_policy=fixed keeps az_list untouched.
  local py=""
  for candidate in "$REPO/.venv-sdk/bin/python" python3; do
    if command -v "$candidate" >/dev/null 2>&1; then
      py="$candidate"
      break
    fi
  done
  [ -n "$py" ] || return 0
  if [ -z "${HW_ACCESS_KEY:-}" ] && [ ! -f "$SECRETS_DIR/hw.env" ] && [ ! -f "$HOME/.huaweicloud/credentials" ]; then
    return 0
  fi
  log "resolving availability zones (az_policy from deploy-inputs.yaml)"
  "$py" "$REPO/scripts/resolve-az.py" || warn "could not resolve AZs; keeping the current az_list"
}

run_setup() {
  # One-command onboarding for a new SA/developer machine. install-tools.sh
  # prints what it will install (and honors DRY_RUN=1); host-check.sh is
  # read-only and stops on anything that would fail later.
  log "phase 0: installing missing local tools"
  "$REPO/scripts/install-tools.sh"
  if [ "${DRY_RUN:-0}" = "1" ]; then
    ok "dry run: no tools installed, host-check skipped"
    return 0
  fi
  log "phase 0: checking the operator host"
  "$REPO/scripts/host-check.sh"
  ensure_runtime_dirs
}

run_preflight() {
  resolve_cce_version
  resolve_az
  log "preflight: validating deploy-inputs.yaml"
  python3 "$REPO/scripts/preflight.py" || die "preflight blocked - fix deploy-inputs.yaml and rerun"
  ok "preflight passed; artifacts rendered into $OUT_DIR"
}

run_plan() {
  require terraform
  run_preflight
  log "terraform init"
  terraform -chdir="$TF_DIR" init -input=false -upgrade >/dev/null
  log "terraform plan (saved to tfplan)"
  terraform -chdir="$TF_DIR" plan -input=false -out=tfplan
  ok "plan saved: $TF_DIR/tfplan - review it, then run: ./scripts/deploy.sh apply-infra"
}

run_apply() {
  require terraform
  [ -f "$TF_DIR/tfplan" ] || die "no saved plan; run './scripts/deploy.sh plan' first (never apply without reviewing a plan)"
  log "terraform apply"
  terraform -chdir="$TF_DIR" apply -input=false tfplan
  rm -f "$TF_DIR/tfplan"
  ok "infrastructure ready"
}

run_apply_stream() {
  require terraform python3
  [ -f "$TF_DIR/tfplan" ] || die "no saved plan; run './scripts/deploy.sh plan' first (never apply without reviewing a plan)"
  log "terraform apply (streaming: per-resource start/progress/complete)"
  python3 "$REPO/scripts/apply-stream.py" \
    --dir "$TF_DIR" \
    --plan tfplan \
    --json-log "$OUT_DIR/apply-timeline.jsonl"
  rm -f "$TF_DIR/tfplan"
  ok "infrastructure ready"
}

run_app() {
  require helm kubectl jq terraform
  log "kubeconfig -> $KUBECONFIG_FILE"
  mkdir -p "$(dirname "$KUBECONFIG_FILE")"
  terraform -chdir="$TF_DIR" output -raw kube_config_raw >"$KUBECONFIG_FILE"
  chmod 600 "$KUBECONFIG_FILE"

  ELB_MODE="$(terraform_output "$TF_DIR" elb_mode)"
  ELB_ID="$(terraform_output "$TF_DIR" loadbalancer_id)"
  CERT_ID="$(terraform_output "$TF_DIR" certificate_id)"
  ACL_ID="$(terraform_output "$TF_DIR" client_acl_id 2>/dev/null || true)"
  if [ -z "$ACL_ID" ]; then
    warn "client_acl_id is empty: the ELB listener will have no allow-list (apply the new infrastructure first)"
  fi
  INGRESS_ELB_JSON="$(terraform_output_json "$TF_DIR" ingress_elb 2>/dev/null || echo null)"
  GATEWAY_ELB_JSON="$(terraform_output_json "$TF_DIR" gateway_elb 2>/dev/null || echo null)"
  GATEWAY_IMAGE="$(terraform_output "$TF_DIR" gateway_envoy_image 2>/dev/null || true)"
  GATEWAY_TLS="$(terraform_output "$TF_DIR" gateway_tls_enabled 2>/dev/null || echo false)"
  APP_ENV_JSON="$(terraform_output_json "$TF_DIR" app_env)"
  IMAGE="$(terraform_output "$TF_DIR" litellm_image)"

  NAMESPACE="${NAMESPACE:-litellm}"
  RELEASE="${RELEASE:-litellm}"

  kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 || kubectl create namespace "$NAMESPACE"

  log "namespace secret (values from Terraform, provider keys from app.env if present)"
  secret_args=(
    --from-literal=DATABASE_URL="$(jq -r .DATABASE_URL <<<"$APP_ENV_JSON")"
    --from-literal=LITELLM_MASTER_KEY="$(jq -r .LITELLM_MASTER_KEY <<<"$APP_ENV_JSON")"
    --from-literal=LITELLM_SALT_KEY="$(jq -r .LITELLM_SALT_KEY <<<"$APP_ENV_JSON")"
    --from-literal=REDIS_HOST="$(jq -r .REDIS_HOST <<<"$APP_ENV_JSON")"
    --from-literal=REDIS_PORT="$(jq -r .REDIS_PORT <<<"$APP_ENV_JSON")"
    --from-literal=REDIS_PASSWORD="$(jq -r .REDIS_PASSWORD <<<"$APP_ENV_JSON")"
    --from-literal=REDIS_SSL="$(jq -r .REDIS_SSL <<<"$APP_ENV_JSON")"
  )
  if [ -f "$SECRETS_DIR/app.env" ]; then
    secret_args+=(--from-env-file="$SECRETS_DIR/app.env")
  else
    warn "$SECRETS_DIR/app.env not found: model provider keys are not configured"
  fi
  kubectl -n "$NAMESPACE" create secret generic litellm-secrets \
    "${secret_args[@]}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

  # Gateway HTTPS (optional): certificate and key from the CSMS secret named
  # by gateway_tls_csms_secret_name. Written to a 0700 temp dir only for the
  # kubectl call; the chart references the Secret by name.
  if [ "$GATEWAY_TLS" = "true" ]; then
    log "gateway TLS secret litellm-gateway-tls (from CSMS)"
    tls_dir="$(umask 077 && mktemp -d)"
    terraform -chdir="$TF_DIR" output -json gateway_tls | jq -r .certificate >"$tls_dir/tls.crt"
    terraform -chdir="$TF_DIR" output -json gateway_tls | jq -r .private_key >"$tls_dir/tls.key"
    kubectl -n "$NAMESPACE" create secret tls litellm-gateway-tls \
      --cert="$tls_dir/tls.crt" --key="$tls_dir/tls.key" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    rm -rf "$tls_dir"
  fi

  # SWR pull secret (supply chain = swr): same 24h credential mirror-image.sh
  # uses; refreshed on every deploy-app so an expired secret never surfaces as
  # ImagePullBackOff days later.
  case "$IMAGE" in
    swr.*.myhuaweicloud.com/*)
      swr_region="${IMAGE#swr.}"; swr_region="${swr_region%%.*}"
      if creds="$(SWR_REGION="$swr_region" "$REPO/scripts/mirror-image.sh" --print-creds)"; then
        read -r swr_user swr_pass <<<"$creds"
        kubectl -n "$NAMESPACE" create secret docker-registry swr-cred \
          --docker-server="swr.${swr_region}.myhuaweicloud.com" \
          --docker-username="$swr_user" --docker-password="$swr_pass" \
          --dry-run=client -o yaml | kubectl apply -f - >/dev/null
        log "swr pull secret refreshed (valid 24h)"
      else
        warn "SWR credential fetch failed; keeping the existing swr-cred secret"
      fi
      ;;
  esac

  # Nodes have no public egress. Deploying an upstream registry reference in
  # swr mode guarantees ImagePullBackOff, so fail here with the fix in hand.
  case "$IMAGE" in
    swr.*.myhuaweicloud.com/*) ;;
    ghcr.io/*|docker.io/*|ghcr.nju.edu.cn/*)
      die "image is '$IMAGE' but the supply chain is swr: run scripts/mirror-image.sh <tag> on the bastion first (terraform output litellm_image shows the expected reference)"
      ;;
  esac

  VALUES="$(mktemp)"
  trap 'rm -f "$VALUES"' EXIT
  python3 "$REPO/scripts/render-helm-values.py" \
    --src "$OUT_DIR/helm-values.yaml" \
    --dst "$VALUES" \
    --image "$IMAGE" \
    --mode "$ELB_MODE" \
    --elb-id "$ELB_ID" \
    --cert-id "$CERT_ID" \
    --acl-id "$ACL_ID" \
    --ingress-json "$INGRESS_ELB_JSON" \
    --gateway-json "$GATEWAY_ELB_JSON" \
    --gateway-image "$GATEWAY_IMAGE" \
    --gateway-tls "$GATEWAY_TLS"

  log "helm upgrade --install (migration job runs first as a pre-install hook)"
  helm upgrade --install "$RELEASE" "$REPO/charts/litellm" \
    --namespace "$NAMESPACE" \
    --values "$VALUES" \
    --set existingSecret=litellm-secrets \
    --wait --timeout "${HELM_TIMEOUT:-25m}"
  ok "gateway deployed"
}

run_verify() {
  require terraform kubectl curl jq
  ENDPOINT="$(terraform_output "$TF_DIR" gateway_url)"
  if [ -z "$ENDPOINT" ]; then
    # Neither Terraform mode owns the endpoint here: in ingress mode the CCE
    # controller creates the ELB, in Gateway API mode the Envoy Gateway add-on
    # does. Both publish the ELB private IP on the object status, so read it back.
    NAMESPACE="${NAMESPACE:-litellm}"
    SCHEME="http"
    if [ -n "$(terraform_output "$TF_DIR" certificate_id)" ]; then SCHEME="https"; fi
    log "waiting for the Gateway or Ingress to report its ELB private IP"
    ELB_IP=""
    for _ in $(seq 1 60); do
      ELB_IP="$(kubectl -n "$NAMESPACE" get gateway -o jsonpath='{.items[0].status.addresses[0].value}' 2>/dev/null || true)"
      if [ -z "$ELB_IP" ]; then
        ELB_IP="$(kubectl -n "$NAMESPACE" get ingress -o jsonpath='{.items[0].status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
      fi
      if [ -n "$ELB_IP" ]; then break; fi
      sleep 5
    done
    [ -n "$ELB_IP" ] || die "neither the Gateway nor the Ingress reported an ELB private IP after 5 minutes; check 'kubectl -n $NAMESPACE get gateway,ingress'"
    if [ "$SCHEME" = "http" ] && [ "$(kubectl -n "$NAMESPACE" get gateway -o jsonpath='{.items[0].spec.listeners[0].protocol}' 2>/dev/null || true)" = "HTTPS" ]; then
      SCHEME="https"
    fi
    ENDPOINT="$SCHEME://$ELB_IP"
  fi
  log "verifying $ENDPOINT"
  "$REPO/scripts/smoke-test.sh" "$ENDPOINT" || die "smoke test failed; see docs/troubleshooting.md"
  ok "verification passed"
}

run_ingress() {
  # One-shot convergence: delete-and-recreate when the immutable autocreate
  # annotation changed, then prove the ELB private IP actually serves.
  local mode
  mode="$(terraform_output "$TF_DIR" elb_mode 2>/dev/null || true)"
  [ "$mode" != "gateway" ] || die "elb_mode=gateway: the Envoy Gateway add-on owns the ELB; run './scripts/deploy.sh gateway' instead"
  "$REPO/scripts/ingress-apply.sh"
  log "next: CONFIRM=yes ./scripts/deploy.sh elb-logs  (binds this ELB's access log to LTS)"
}

run_elb_logs() {
  # The Ingress ELB appears only after deploy-app, so the first apply cannot
  # bind its access log. Terraform finds it by its fixed name on the next plan
  # (data.huaweicloud_elb_loadbalancers.ingress). The binding then stays in
  # state, and a re-created Ingress is re-bound by any later apply.
  require terraform
  local mode
  mode="$(terraform_output "$TF_DIR" elb_mode)"
  case "$mode" in
    ingress) ;;
    standalone) ok "elb_mode=standalone: the access log is bound by apply-infra"; return 0 ;;
    gateway) ok "elb_mode=gateway: the layer-4 ELB has no access log; Envoy's stdout is collected instead"; return 0 ;;
  esac

  log "terraform plan (elb-logs: expect huaweicloud_elb_log.ingress to be created or replaced)"
  terraform -chdir="$TF_DIR" plan -input=false -out=tfplan
  if [ "${CONFIRM:-}" != "yes" ]; then
    warn "review the plan above, then re-run: CONFIRM=yes ./scripts/deploy.sh elb-logs"
    return 0
  fi
  terraform -chdir="$TF_DIR" apply -input=false tfplan
  rm -f "$TF_DIR/tfplan"
  terraform -chdir="$TF_DIR" state list | grep -q '^huaweicloud_elb_log.ingress' \
    || die "no Ingress ELB named after this stack was found: run './scripts/deploy.sh ingress' first"
  ok "Ingress ELB access log bound to LTS"
}

run_gateway() {
  # Gateway API: no immutable annotation to converge. Wait for the add-on to
  # programme the Gateway, then prove readiness through the ELB private IP it reports.
  "$REPO/scripts/gateway-apply.sh"
}

run_seal() {
  # The reference design ends with nothing in the VPC reachable from the
  # internet. Only the bastion ever had a public IP, so sealing is one switch:
  # bastion_eip_enabled. It is written into deploy-inputs.yaml rather than passed
  # as -var, so the next plain apply cannot silently re-create the EIP.
  #
  # Terraform only knows the EIP it created, so an EIP belonging to something
  # else in the account is never touched.
  local target="$1" label="seal"
  [ "$target" = "true" ] && label="unseal"
  require terraform python3

  if ! python3 -c 'import sys,yaml
d=yaml.safe_load(open(sys.argv[1]))
v=[i.get("value") for s in d.values() if isinstance(s,list) for i in s
   if isinstance(i,dict) and i.get("key")=="bastion_enabled"]
sys.exit(0 if v and v[0] else 1)' "$REPO/deploy-inputs.yaml"; then
    die "bastion_enabled is false: there is no bastion EIP to $label"
  fi

  python3 "$REPO/scripts/set-input.py" bastion_eip_enabled "$target"
  run_preflight
  log "terraform plan ($label: only the bastion EIP and its association change)"
  terraform -chdir="$TF_DIR" plan -input=false -out=tfplan

  if [ "${CONFIRM:-}" != "yes" ]; then
    warn "review the plan above, then re-run: CONFIRM=yes ./scripts/deploy.sh $label"
    return 0
  fi

  terraform -chdir="$TF_DIR" apply -input=false tfplan
  rm -f "$TF_DIR/tfplan"

  if [ "$target" = "false" ]; then
    local ip
    ip="$(terraform_output "$TF_DIR" bastion_public_ip 2>/dev/null || true)"
    [ -z "$ip" ] || die "seal failed: bastion_public_ip is still $ip"
    terraform -chdir="$TF_DIR" state list | grep -q 'huaweicloud_vpc_eip' && die "seal failed: an EIP is still in state"
    ok "sealed: no public IP left in this stack; the bastion answers only from inside the VPC"
    log "re-open for maintenance: CONFIRM=yes ./scripts/deploy.sh unseal (the address will change)"
  else
    ok "unsealed: bastion public IP $(terraform_output "$TF_DIR" bastion_public_ip 2>/dev/null || echo '<pending>')"
  fi
}

run_models() {
  # Phase 3. Models and fallbacks live in models.yaml; nothing here touches
  # Terraform, and phase 2 never reads this file.
  require python3
  local snapshot="$STATE_DIR/models.applied.yaml"
  local previous="$STATE_DIR/models.prev.yaml"
  local file="$REPO/models.yaml"

  if [ "$MODELS_ACTION" = "--rollback" ]; then
    [ -f "$previous" ] || die "no previous snapshot at $previous - nothing to roll back to"
    cp "$previous" "$file"
    ok "models.yaml restored from $previous"
    MODELS_ACTION="--apply"
  fi

  [ -f "$file" ] || die "models.yaml is missing"

  log "phase 3: validating models.yaml"
  python3 "$REPO/scripts/preflight.py" --with-models --check-only --skip-network >/dev/null \
    || die "models.yaml is invalid - run 'python3 scripts/preflight.py --with-models' to see why"

  if [ "$MODELS_ACTION" = "--check" ]; then
    python3 "$REPO/scripts/models-diff.py" --current "$snapshot" --next "$file"
    printf '\n%s\n' "nothing has been changed. to apply: ./scripts/deploy.sh models --apply" >&2
    return 0
  fi

  log "phase 3: rendering models + fallbacks into the gateway config"
  python3 "$REPO/scripts/preflight.py" --with-models >/dev/null

  if [ "${MODELS_DRY_RUN:-0}" = "1" ]; then
    ok "dry run: rendered $OUT_DIR/helm-values.yaml, nothing sent to the cluster"
    return 0
  fi

  if [ "$REMOTE" = "1" ]; then
    "$REPO/scripts/remote-deploy.sh" deploy-app
  else
    run_app
  fi

  mkdir -p "$STATE_DIR"
  [ -f "$snapshot" ] && cp "$snapshot" "$previous"
  cp "$file" "$snapshot"
  ok "applied; snapshot -> $snapshot (rollback: ./scripts/deploy.sh models --rollback)"
}

run_verify_ui() {
  # Operator-eye verification: the HTML and a rendered screenshot, fetched
  # through the bastion because nothing in this stack has a public endpoint.
  "$REPO/scripts/verify-ui.sh"
}

run_bastion_key() {
  # Terraform owns the keypair. Write the private half somewhere the SSH/rsync
  # paths can use, 0600, under $STATE_DIR (outside the repository).
  local out="$STATE_DIR/bastion_key"
  local key
  key="$(terraform_output "$TF_DIR" bastion_private_key 2>/dev/null || true)"
  if [ -z "$key" ]; then
    if [ -f "$out" ]; then
      log "no Terraform-generated key (operator supplied one); keeping $out"
      return 0
    fi
    die "bastion_private_key is empty: the operator supplied bastion_public_key, use their private key"
  fi
  mkdir -p "$(dirname "$out")"
  ( umask 077; printf '%s\n' "$key" >"$out" )
  chmod 600 "$out"
  # ssh(1) reads <key>.pub to decide which key to offer. A stale .pub makes it
  # offer a key the server never received, and every login fails as "Permission
  # denied (publickey)" while the private half is perfectly fine.
  ssh-keygen -y -f "$out" >"$out.pub" 2>/dev/null || rm -f "$out.pub"
  [ -f "$out.pub" ] && chmod 644 "$out.pub"
  ok "wrote $out"
  log "ssh -i $out root@$(terraform_output "$TF_DIR" bastion_public_ip 2>/dev/null || echo '<bastion-ip>')"
}

if [ "$REMOTE" = "1" ]; then
  # In-cluster stages cannot run here: hand the whole bundle to the bastion.
  case "$STAGE" in
    models) run_models ;;
    bastion-check)
      if [ "$BASTION_PREPARE" = "1" ]; then
        exec "$REPO/scripts/remote-deploy.sh" bastion-check --prepare
      else
        exec "$REPO/scripts/remote-deploy.sh" bastion-check
      fi
      ;;
  seal) run_seal false ;;
  unseal) run_seal true ;;
    deploy-app | verify | all) exec "$REPO/scripts/remote-deploy.sh" "$STAGE" ;;
    *) die "--remote only applies to bastion-check, deploy-app, verify and all (got '$STAGE')" ;;
  esac
fi

case "$STAGE" in
  setup) run_setup ;;
  host-check) exec "$REPO/scripts/host-check.sh" ;;
  bastion-check)
    if [ "$BASTION_PREPARE" = "1" ]; then
      exec "$REPO/scripts/remote-deploy.sh" bastion-check --prepare
    else
      exec "$REPO/scripts/remote-deploy.sh" bastion-check
    fi
    ;;
  preflight) run_preflight ;;
  plan) run_plan ;;
  apply-infra) run_apply ;;
  apply-stream) run_apply_stream ;;
  deploy-app) run_app ;;
  verify) run_verify ;;
  bastion-key) run_bastion_key ;;
  ingress) run_ingress ;;
  gateway) run_gateway ;;
  elb-logs) run_elb_logs ;;
  verify-ui) run_verify_ui ;;
  models) run_models ;;
  all)
    run_plan
    run_apply
    run_app
    run_verify
    ;;
  *)
    die "unknown stage '$STAGE' (setup|host-check|preflight|plan|apply-infra|apply-stream|deploy-app|verify|bastion-check|ingress|gateway|elb-logs|verify-ui|bastion-key|models|seal|unseal|all)"
    ;;
esac
