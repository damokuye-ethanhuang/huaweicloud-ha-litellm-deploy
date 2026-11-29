#!/usr/bin/env bash
# Runs ON the bastion, streamed by scripts/remote-deploy.sh.
#
#   BASTION_PREPARE=1 bash bastion-check-remote.sh   # check + download/install
#   bash bastion-check-remote.sh                     # check only
#
# The bastion needs a shell, curl/tar/jq, kubectl and helm; docker is optional
# but required by scripts/mirror-image.sh. Nothing here uses AK/SK or reads the
# LiteLLM Secret: this host only receives the kubeconfig and the rendered bundle
# later. Packages are installed only when BASTION_PREPARE=1 says so explicitly.
set -euo pipefail

PREPARE="${BASTION_PREPARE:-0}"
KUBECTL_VERSION="${KUBECTL_VERSION:-v1.37.1}"
HELM_VERSION="${HELM_VERSION:-3.16.3}"
INSTALL_DOCKER="${BASTION_INSTALL_DOCKER:-0}"
FAIL=0

case "$KUBECTL_VERSION" in v*) ;; *) KUBECTL_VERSION="v$KUBECTL_VERSION" ;; esac
case "$HELM_VERSION" in v*) HELM_VERSION="${HELM_VERSION#v}" ;; esac
case "$KUBECTL_VERSION" in v[0-9]*.[0-9]*.[0-9]*) ;; *) echo "[fail] invalid KUBECTL_VERSION=$KUBECTL_VERSION" >&2; exit 2 ;; esac
case "$HELM_VERSION" in [0-9]*.[0-9]*.[0-9]*) ;; *) echo "[fail] invalid HELM_VERSION=$HELM_VERSION" >&2; exit 2 ;; esac

log() { printf '[check] %s\n' "$*" >&2; }
ok() { printf '  [ ok ] %s\n' "$*" >&2; }
warn() { printf '  [warn] %s\n' "$*" >&2; }
bad() { printf '  [fail] %s\n' "$*" >&2; FAIL=1; }

case "$(uname -m)" in
  x86_64 | amd64) ARCH=amd64 ;;
  aarch64 | arm64) ARCH=arm64 ;;
  *) bad "unsupported architecture: $(uname -m)"; ARCH="" ;;
esac
log "bastion: $(uname -s) $(uname -m), prepare=${PREPARE}"

have() { command -v "$1" >/dev/null 2>&1; }

missing=()
for tool in bash curl tar jq kubectl helm; do
  if have "$tool"; then
    ok "$tool present"
  else
    bad "$tool missing"
    missing+=("$tool")
  fi
done

if have docker; then
  ok "docker present"
else
  warn "docker is missing; scripts/mirror-image.sh needs it (or use a prebuilt SWR image)"
fi

if have kubectl; then
  ok "kubectl: $(kubectl version --client 2>/dev/null | head -1)"
fi
if have helm; then
  ok "helm: $(helm version --short 2>/dev/null || true)"
fi

if avail="$(df -Pk /usr/local 2>/dev/null | awk 'NR==2 {print $4}')"; then
  if [ "${avail:-0}" -lt 1048576 ]; then
    warn "less than 1 GiB free on /usr/local"
  else
    ok "disk: $((avail / 1024)) MiB free"
  fi
fi

if [ "$PREPARE" = "1" ]; then
  SUDO=""
  if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then SUDO="sudo"; else bad "not root and sudo is unavailable"; fi
  fi

  pkgs=()
  for cmd in curl tar jq; do
    have "$cmd" || pkgs+=("$cmd")
  done
  have curl || pkgs+=("ca-certificates")
  if [ "${#pkgs[@]}" -gt 0 ]; then
    log "installing base packages: ${pkgs[*]}"
    if command -v apt-get >/dev/null 2>&1; then
      $SUDO apt-get update -qq
      DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y -qq "${pkgs[@]}" >/dev/null
    elif command -v dnf >/dev/null 2>&1; then
      $SUDO dnf install -y -q "${pkgs[@]}" >/dev/null
    elif command -v yum >/dev/null 2>&1; then
      $SUDO yum install -y -q "${pkgs[@]}" >/dev/null
    else
      bad "no supported package manager (apt-get/dnf/yum); install: ${pkgs[*]}"
    fi
  fi

  if ! have kubectl && [ -n "$ARCH" ]; then
    log "downloading kubectl $KUBECTL_VERSION"
    tmp="$(mktemp)"
    if curl -fsSL --retry 3 --connect-timeout 10 \
      "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${ARCH}/kubectl" -o "$tmp"; then
      $SUDO install -m 0755 "$tmp" /usr/local/bin/kubectl
      ok "kubectl installed"
    else
      bad "kubectl download failed; check outbound 443 or use a private IMS image with kubectl preinstalled"
    fi
    rm -f "$tmp"
  fi

  if ! have helm && [ -n "$ARCH" ]; then
    log "downloading helm $HELM_VERSION"
    tmp="$(mktemp -d)"
    mirror="https://mirrors.huaweicloud.com/helm/${HELM_VERSION}/helm-${HELM_VERSION}-linux-${ARCH}.tar.gz"
    fallback="https://get.helm.sh/helm-${HELM_VERSION}-linux-${ARCH}.tar.gz"
    if ! curl -fsSL --retry 3 --connect-timeout 10 "$mirror" -o "$tmp/helm.tgz" 2>/dev/null; then
      curl -fsSL --retry 3 --connect-timeout 10 "$fallback" -o "$tmp/helm.tgz"
    fi
    tar -xzf "$tmp/helm.tgz" -C "$tmp"
    $SUDO install -m 0755 "$tmp/linux-${ARCH}/helm" /usr/local/bin/helm
    rm -rf "$tmp"
    ok "helm installed"
  fi

  if [ "$INSTALL_DOCKER" = "1" ] && ! have docker; then
    log "installing docker (BASTION_INSTALL_DOCKER=1)"
    if command -v apt-get >/dev/null 2>&1; then
      DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y -qq docker.io >/dev/null
    elif command -v dnf >/dev/null 2>&1; then
      $SUDO dnf install -y -q docker >/dev/null
    elif command -v yum >/dev/null 2>&1; then
      $SUDO yum install -y -q docker >/dev/null
    fi
    $SUDO systemctl enable --now docker 2>/dev/null || true
  fi
fi

# Re-check after prepare; this is the actual pass/fail signal.
for tool in bash curl tar jq kubectl helm; do
  have "$tool" || bad "$tool still missing after prepare"
done
if have kubectl && have helm; then
  ok "bastion toolchain ready: kubectl $(kubectl version --client 2>/dev/null | head -1 | sed 's/.*: //'), helm $(helm version --short 2>/dev/null || true)"
fi

if [ "$FAIL" -ne 0 ]; then
  printf '\n[fail] bastion environment is incomplete.\n' >&2
  if [ "$PREPARE" != "1" ]; then
    printf '  prepare it: ./scripts/deploy.sh bastion-check --prepare\n' >&2
  fi
  printf '  escaping: private IMS image with kubectl/helm preinstalled (bastion_image_name); see docs/inputs-guide.md and docs/deployment-optimizations.md sections 6/8.\n' >&2
  exit 1
fi

printf '\n[ ok ] bastion check passed; kubeconfig is delivered by --remote deploy-app.\n' >&2
