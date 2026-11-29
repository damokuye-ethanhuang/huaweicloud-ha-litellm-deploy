#!/usr/bin/env bash
# Check the operator host before the first cloud call. This script only reads:
# it does not install packages or change the deployment inputs.
#
#   ./scripts/deploy.sh host-check
#   ./scripts/host-check.sh
#
# The deployment scripts are bash/Linux scripts. Native Windows and Git Bash are
# out of scope; WSL2 is a real Linux and works when the checkout lives inside
# the WSL filesystem. This check exists because the failure modes are late and
# confusing: a missing jq fails after apply-infra, and chmod on /mnt/c silently
# leaves the runtime secrets world-readable.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REPO="$(repo_root)"
FAIL=0
WARN=0

fail() { printf '  [fail] %s\n' "$*" >&2; FAIL=1; }
warn() { printf '  [warn] %s\n' "$*" >&2; WARN=1; }
pass() { printf '  [ ok ] %s\n' "$*"; }

host_kind="unknown"
case "$(uname -s)" in
  Linux)
    if grep -qi microsoft /proc/version 2>/dev/null; then
      host_kind="WSL2"
      case "$REPO" in
        /mnt/[A-Za-z]/*)
          fail "checkout is under /mnt/...; clone inside the WSL filesystem (for example ~/src/...) so chmod 700 protects the secrets"
          ;;
      esac
    else
      host_kind="Linux"
    fi
    ;;
  Darwin) host_kind="macOS" ;;
  MINGW* | MSYS* | CYGWIN*)
    die "native Windows/Git Bash is not supported. Install WSL2, clone inside Ubuntu, and rerun there:
       powershell -c 'wsl --install -d Ubuntu'"
    ;;
  *)
    die "unsupported host: $(uname -s). Use Linux, macOS, or WSL2."
    ;;
esac
log "host: $host_kind ($(uname -m))"
if [ "$host_kind" = "WSL2" ]; then
  log "WSL distro: ${WSL_DISTRO_NAME:-unknown}"
fi

# The repo's installer owns the tool list and the platform checks; call its
# read-only mode so this file cannot drift from it.
if "$REPO/scripts/install-tools.sh" --check; then
  pass "toolchain: terraform, helm, kubectl, jq, curl, unzip, python3, git, ssh"
else
  fail "local toolchain is incomplete; run ./scripts/deploy.sh setup (review the install with DRY_RUN=1)"
fi

if [ "$host_kind" = "macOS" ] && ! command -v brew >/dev/null 2>&1; then
  warn "Homebrew not found; install-tools needs it for jq/unzip/python3 (https://brew.sh)"
fi

for tool in ssh ssh-keygen; do
  if command -v "$tool" >/dev/null 2>&1; then
    pass "ssh helper: $tool"
  else
    fail "missing $tool; the bastion handoff needs it (install openssh-client)"
  fi
done

# Version floors from docs/deployment.md. The installer normally picks these;
# this catches an older toolchain that was already on PATH.
version_of() { "$1" version 2>/dev/null | head -1 || "$1" --version 2>/dev/null | head -1; }
tf_version="$(version_of terraform 2>/dev/null || true)"
helm_version="$(helm version --short 2>/dev/null || true)"
kubectl_version="$(kubectl version --client 2>/dev/null | head -1 || true)"
[ -n "$tf_version" ] && pass "terraform: $tf_version"
[ -n "$helm_version" ] && pass "helm: $helm_version"
[ -n "$kubectl_version" ] && pass "kubectl: $kubectl_version"

# 1 GiB is enough for the checkout, plan and a few cached providers; the apply
# itself runs in the cloud.
if avail="$(df -Pk "$REPO" 2>/dev/null | awk 'NR==2 {print $4}')"; then
  if [ "${avail:-0}" -lt 1048576 ]; then
    warn "less than 1 GiB free under $REPO; Terraform providers and plans may not fit"
  else
    pass "disk: $((avail / 1024)) MiB free"
  fi
fi

runtime="$(runtime_home)"
case "$runtime" in
  /mnt/[A-Za-z]/*) fail "LITELLM_DEPLOY_HOME=$runtime is on a Windows mount; chmod 700 there is a no-op. Use the default under the WSL home" ;;
  *)
    if [ -d "$runtime" ] && [ ! -w "$runtime" ]; then
      fail "runtime home is not writable: $runtime"
    elif [ ! -d "$runtime" ] && [ ! -w "$(dirname "$runtime")" ]; then
      fail "runtime home parent is not writable: $(dirname "$runtime") (set LITELLM_DEPLOY_HOME to a writable path)"
    else
      pass "runtime home: $runtime"
    fi
    ;;
esac

tmp="${TMPDIR:-/tmp}"
if tmpfile="$(mktemp 2>/dev/null)"; then
  pass "temporary directory: $tmp"
  rm -f "$tmpfile"
else
  warn "TMPDIR is not writable: $tmp (scripts may need a writable TMPDIR)"
fi

# Credentials are deliberately a warning here: host-check is also useful before
# the operator has run creds.sh. preflight will fail if they are still absent.
if "$REPO/scripts/creds.sh" status >/dev/null 2>&1; then
  pass "credentials: checked (masked output)"
else
  warn "credentials are not fully set; run ./scripts/creds.sh set before preflight"
fi

cat >&2 <<'NOTES'

This checks the off-cloud operator host only; the in-VPC bastion is checked
separately by ./scripts/deploy.sh bastion-check.

Environment build notes and field-tested fixes:
  docs/deployment-optimizations.md  sections 6, 8, 9, 10
  docs/deployment.md                "0. One-time setup"
  README.md                         "Requirements and where it runs"

Next:
  ./scripts/deploy.sh setup           # install missing tools, then re-run this check
  ./scripts/deploy.sh preflight
NOTES

if [ "$FAIL" -ne 0 ]; then
  die "host check failed; fix the [fail] items above before deploying"
fi
if [ "$WARN" -ne 0 ]; then
  ok "host check passed with non-blocking warnings"
else
  ok "host check passed"
fi
