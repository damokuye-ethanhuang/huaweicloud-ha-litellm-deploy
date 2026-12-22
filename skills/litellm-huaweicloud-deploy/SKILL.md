---
name: litellm-huaweicloud-deploy
description: "Use when deploying HA LiteLLM on Huawei Cloud (private CCE). Terraform builds a private VPC, three-worker CCE, RDS PostgreSQL HA and DCS Redis HA; Helm runs three replicas behind an internal ELB, then verify proves readiness and headers."
version: 1.4.1
license: Apache-2.0
compatibility: "Linux, macOS, or Windows 11/10 with WSL2 (use scripts/windows-setup.ps1 then scripts/windows-deploy.ps1; Bash stages do not run natively). Needs the repository checkout, Terraform 1.17+, Helm 3.16+, kubectl, python3, and Huawei Cloud credentials exported in the shell; only the bastion can reach the cluster and the internal ELB."
metadata:
  hermes:
    tags: [litellm, huaweicloud, cce, terraform, helm, deployment, internal-only]
    category: software-development
    requires_tools: [terminal, read_file, write_file, patch, search_files]
    requires_toolsets: [terminal]
---

# Deploy LiteLLM on Huawei Cloud

Deploys an internal-only LiteLLM gateway: CCE (3 workers, 1/AZ) on an
`overlay_l2` container tunnel network, behind a **private** ELB owned either by
the CCE Ingress controller or by the CCE Envoy Gateway add-on (`elb_mode`),
RDS PostgreSQL HA, DCS Redis HA, LTS logs, AOM metrics, encryption via KMS/DEW,
and one bastion that is the only public host.

**The repository is the source of truth.** This skill describes the flow and the
decisions; commands, parameters and validation live in the repo. If they
disagree, the repo wins — update this file.

Repo: `huaweicloud-ha-litellm-deploy`. If it is not present, ask for the clone
URL. Do not deploy from memory.

Run every command below **from the repository root** — the paths are relative to
it. Installing this skill copies only `SKILL.md`, so the checkout is what makes
the commands exist.

---

## 0. Who runs what, where

This is the part people get wrong. A laptop outside the VPC can create
infrastructure (cloud APIs are public) but **cannot reach the cluster or the
gateway** — the CCE API has no public endpoint and the ELB is internal.

| Stage | Runs on | Why |
|---|---|---|
| `preflight` | your machine | renders artifacts only, offline |
| `plan` | your machine | cloud API only |
| `apply-infra` | your machine | cloud API only; 20–40 min |
| `apply-stream` | your machine | same apply, live per-resource progress from `apply -json` |
| `setup` | your machine | installs missing toolchain, then runs `host-check` |
| `host-check` | your machine | OS/WSL, toolchain, disk and credentials before any cloud call |
| `bastion-check` | **bastion** (driven from your machine) | kubectl/helm/packages; `--prepare` installs them before `deploy-app` |
| `deploy-app` | **bastion** | needs cluster API + helm |
| `verify` | **bastion** | the ELB private IP is routable from inside the VPC only, and it only exists after the Ingress reconciles |
| `ingress` | your machine (drives the bastion) | converges the immutable `elb.autocreate` annotation, then proves the ELB private IP serves |
| `gateway` | your machine (drives the bastion) | Gateway API path: waits for `Programmed`, reads the ELB private IP from the Gateway status, proves readiness |
| `verify-ui` | your machine (drives the bastion) | `/ui/` HTML + headless-Chrome screenshot as evidence |
| day-2 kubectl | **bastion** | same reason |

### Two facts that decide most of the design

1. **Container network is `overlay_l2`** (VXLAN tunnel, `172.16.0.0/16` by
   default, /28 blocks per node). Pod IPs are **not** routable from the VPC:
   pod-to-RDS/Redis traffic is source-NATed to the node address. Consequences:
   the data subnet allows the **app** subnet, not `pod_cidr`; pods cannot hold
   EIPs or security groups; nothing outside the cluster can reach a pod
   directly. The three ranges (VPC `10.0.0.0/22`, container `172.16.0.0/16`,
   service `10.247.0.0/16`) must be disjoint.
2. **Entry point ownership depends on `elb_mode`.** In `ingress` (default)
   Terraform creates no ELB; `kubernetes.io/elb.autocreate` builds a dedicated
   internal L7 balancer with its private IP in the **access (front) subnet** and
   backends in the **app subnet**; read the IP from
   `kubectl get ingress ... .status.loadBalancer.ingress[0].ip`. In `gateway`
   the CCE Envoy Gateway add-on owns the ELB; read it from
   `kubectl get gateway ... .status.addresses[0].value`. In `standalone`
   Terraform owns the ELB, for the case where something outside CCE must manage
   it. Never assume one mode's status field exists in the other.

3. **Nodes have no public egress, ever.** No NAT gateway is created unless
   `model_endpoint_mode = nat` (public model APIs). Images travel
   bastion -> SWR -> pods (`image_supply_chain = swr`, `swr_org` in
   deploy-inputs): run `scripts/mirror-image.sh <version>` on the bastion
   before the first `deploy-app` of a version. `deploy-app` refuses an image
   that still points at a public registry, and both deploy paths refresh the
   24h `swr-cred` pull secret automatically.

The bastion is the only host with a public EIP. `--remote` makes the handoff
automatic: it bundles rendered values, the chart, the Secret contents and the
kubeconfig, uploads them, and runs helm there. The bastion needs **kubectl,
helm and basic shell tools** — no Terraform, no cloud credentials.

### Envoy Gateway: when and why

`elb_mode` selects who owns the entry point and which data plane enforces policy:

| Mode | ELB owner | Best for |
|---|---|---|
| `ingress` (default) | CCE Ingress controller | simplest internal HTTP/HTTPS; ELB listener ACL and TLS annotations are available |
| `gateway` | CCE **Envoy Gateway** add-on | Gateway API portability and Envoy-level policy, including the client-visible header allow-list |
| `standalone` | Terraform | an external system must own the ELB |

Choose `gateway` when at least one of these is true:

1. **You need response-header sanitation.** The LiteLLM upstream emits ~20
   `x-litellm-*` headers (call id, model id, cost, cache key, retries). The
   chart's `EnvoyExtensionPolicy` Lua allow-list drops everything not explicitly
   kept and renames `x-litellm-call-id` to `x-hwc-call-id`. A CCE ELB Ingress
   cannot inspect or rewrite dynamic response headers; this contract is only
   enforceable on the Envoy data plane.
2. **You want standard Gateway API objects.** `Gateway` + `HTTPRoute` are
   portable across implementations; the CCE-specific part is reduced to the
   `EnvoyProxy` ELB annotation. That keeps host/path/header routing,
   canary/weighted backends and future policy in Kubernetes objects instead of
   ELB annotations.
3. **You need Envoy traffic policy.** Retries, timeouts, per-route header
   manipulation, mirroring, rate limiting and ext-proc style extensions are
   native to Envoy Gateway; doing them on the CCE Ingress means inventing
   annotations or an extra proxy.
4. **You want a managed data plane.** Terraform installs and pins the add-on
   (`huaweicloud_cce_addon`, `envoy_gateway_version`, currently `1.0.52`); the
   Envoy image comes from SWR `hwofficial/envoy`, not Docker Hub, so nodes need
   no public egress. There is no separate control plane to operate.
5. **You want one private-only model.** The add-on creates an **internal** ELB
   from the `EnvoyProxy` annotation; there is no EIP and no public listener.

Trade-offs, accept them explicitly:

- **No listener ACL on the Gateway-created ELB.** The Ingress `elb.acl-*`
  annotations do not apply. Source restriction is VPC-level only. If the
  customer requires `client_cidrs` enforced at the ELB today, use `ingress`, or
  add a security-group/NACL front door — that is a design decision, not a
  workaround.
- **HTTP only in this chart.** The Gateway listens on port 80. TLS and mTLS are
  not implemented on this path yet; Ingress mode is the TLS-ready path.
- **One more data plane.** Envoy runs as a Deployment with two containers
  (Envoy + shutdown manager), consuming cluster capacity and adding a hop.
- **The ELB is not a Terraform resource.** `terraform output gateway_elb` is a
  parameter block, not an ELB id; the private IP comes from the Gateway status.
  Destroy/uninstall order matters, and a failed add-on leaves no ELB.
- **Naming is shared.** The add-on names the data-plane Deployment/Service after
  the Gateway, so the Gateway must be `<release>-gateway`; otherwise an existing
  app Service/Deployment with the same name blocks admission.
- **Policy errors fail closed.** An invalid Lua policy makes Envoy Gateway set a
  500 direct response for the route; always check the policy status is
  `Accepted`, not just that the ELB answers.
- **ELB flavor is L4.** The data plane is a TCP `LoadBalancer` Service, so CCE
  requires `l4_flavor_name`; use the elastic `L4_flavor.elb.pro.max`, not the
  Ingress `L7_flavor.*`.

## 1. Environment, then orient

### 1.1 Step 0 - pick the host before running anything

A wrong host shows up 20 minutes into `apply-infra`, so settle it first.

| Host | Verdict |
|---|---|
| Linux VM, macOS | supported - the reference setup |
| Windows + WSL2 (Ubuntu 22.04+) | supported - clone inside the WSL filesystem |
| Windows + Git Bash | untested - path translation and a no-op `chmod` fail late |
| Windows native (PowerShell, cmd) | supported via wrapper + WSL2 - `scripts/windows-deploy.ps1` |

**Recommended: run the agent on a Linux VM in the cloud**, not a laptop. Hermes
on a small ECS is the cheapest reliable option, and Claude Code, Codex CLI,
Cursor or Gemini CLI are equally fine - the flow only needs a shell. The reasons
are practical: `apply-infra` holds many API connections for 20-40 minutes,
`deploy-app`/`verify` hop through the bastion over ssh, and
`$LITELLM_DEPLOY_HOME` must survive the whole run. Laptop sleep, VPN flaps and
CRLF checkouts all surface as confusing mid-apply failures.

The repo installs its own toolchain, announced first (AGENTS.md forbids silent
installs):

```bash
./scripts/deploy.sh setup    # install missing terraform/helm/kubectl/jq/..., then host-check
```
`setup` announces what it installs (`DRY_RUN=1` previews); `host-check` is read-only and its `[fail]` items block deployment.

The bastion needs kubectl/helm (and curl/tar/jq). Check it after `apply-infra`:
`./scripts/deploy.sh bastion-check`; add `--prepare` to download/install missing
tools before `deploy-app`. Helm uses the Huawei mirror, kubectl `dl.k8s.io`; a
private IMS image (`bastion_image_name`) is the fast path. Never copy local
binaries to the bastion - see `docs/deployment-optimizations.md` §6/§8.

**Scope:** this file is Bash, not a Windows executable. Native PowerShell/cmd
cannot run it directly: use `scripts/windows-deploy.ps1` (WSL2) or run the agent
inside WSL. Git Bash is untested; WSL2 is supported. The bastion is a separate
Linux host: the skill drives it over SSH and places no repo clone or binaries.
On Windows: run `scripts\windows-setup.ps1 -Install` once, reboot, clone inside Ubuntu; never `/mnt/c`.

### 1.2 Read these, in this order

1. `AGENTS.md` — what an agent may and may not do (authoritative).
2. `docs/index.md` — the file map: which document answers which question, and
   what every script and module is for. Start here when the repo is unfamiliar.
3. `deploy-inputs.yaml` — every parameter, with `help` text and validation.
4. `version-presets.yaml` — the validated LiteLLM baseline.
5. `docs/sa-checklist.md` — planning checklist; tick it before stage 1.
6. `docs/deployment-optimizations.md` — environment build lessons (host/bastion checks encode §6/8/9/10); Windows agents: `docs/windows.md`.

## 2. Collect inputs

Only `deploy-inputs.yaml` is edited. One `project_name` renames everything
(`<project>-maas-vpc`, `<project>-maas-cce`, …).

Ask only about what preflight reports as `FAIL`:

```bash
python3 scripts/preflight.py --json     # read results[] where status == "fail"
python3 scripts/inputs-table.py         # human-readable table to paste in chat
```

Group questions: all network CIDRs together, all TLS items together. Never ask
for secrets — Terraform generates them.

The four network fields, precisely:

| Field | Accepts | Meaning |
|---|---|---|
| `client_cidrs` | **private** only | who may call `/v1/*` |
| `admin_cidrs` | **private** only | merged into the same ELB allow-list as `client_cidrs`; admin rights come from key scopes |
| `bastion_ssh_cidrs` | public or private | who may SSH to the bastion — office egress goes here |
| `gateway_private_ip` | optional | pin the ELB private IP for DNS |

A public CIDR in `client_cidrs`/`admin_cidrs` is refused by design: an internal
LB never sees a public source, so such a rule is false comfort.

### Credentials

Never ask for AK/SK in chat. The operator picks one of four paths (detail in
`secrets/README.md`):

1. `./scripts/creds.sh set` - hidden input, 0600 file. It refuses to run without
   a TTY, so an agent cannot fill it in on their behalf.
2. Export `HW_ACCESS_KEY` / `HW_SECRET_KEY` in the shell that runs the
   deployment (for Hermes as a service: `~/.hermes/.env`, then restart).
3. `./scripts/creds.sh set --from-env` after exporting - non-interactive.
4. `~/.huaweicloud/credentials` when the SDK is already configured.

Verify with `./scripts/creds.sh status` (shows the source and a masked AK);
never verify by printing the values.

### Models are not an input (phase 3)

`deploy-inputs.yaml` describes infrastructure and the gateway baseline only.
Preflight never reads a model list, so stages 1-2 complete with no provider at
all - which is what makes "the control plane works" a testable statement.

Models and fallbacks live in `models.yaml` and are applied by their own stage:

```bash
./scripts/deploy.sh models --check      # validate + diff against what is applied
./scripts/deploy.sh models --apply      # render, roll the pods, snapshot
./scripts/deploy.sh models --rollback   # re-apply the previous snapshot
```

Operators paste a table; convert it to this shape:

```
glm-5.3 | https://<maas-vpce-ip>/v2/ | sk-xxx | openai/glm-5.3
deepseek-v4.1-flash | https://<modelarts-vpce-ip>/v1/ | | openai/deepseek-v4.1-flash
```

Column order: `name | api_base | api_key | model`.

- `name` is the tenant-facing contract (`"model": "glm-5.3"`). Never rename it
  after go-live; change `model` or `api_base` instead. `--check` flags a rename.
- `api_base` is not policed. Nodes have no egress, so a public URL simply fails
  at call time; preflight only warns.
- `api_key` empty means the endpoint does not authenticate: keep `api_key_env`
  and leave that variable unset in `app.env`. Never write a key into a YAML file.
- `fallbacks.enabled: true` with no explicit `pairs` means all-to-all among the
  models. Past three models, list pairs explicitly.

## 3. Stage flow

```bash
./scripts/deploy.sh setup          # 0. install tools + local OS/WSL check
./scripts/deploy.sh preflight      # validate + render out/
./scripts/deploy.sh plan           # save tfplan, change nothing
#   ◄── MANDATORY: a human reads the plan before apply
./scripts/deploy.sh apply-infra    # 20–40 min
./scripts/deploy.sh apply-stream   # same saved plan, live progress + $LITELLM_DEPLOY_HOME/out/apply-timeline.jsonl
./scripts/deploy.sh bastion-key           # writes the generated private key
./scripts/deploy.sh bastion-check --prepare   # kubectl/helm/packages on the bastion
./scripts/deploy.sh --remote deploy-app   # helm on the bastion
./scripts/deploy.sh --remote verify       # smoke on the bastion
./scripts/deploy.sh ingress              # converge Ingress (idempotent), prove the ELB private IP
CONFIRM=yes ./scripts/deploy.sh elb-logs # ingress mode: bind that ELB's access log to LTS
./scripts/deploy.sh gateway              # Gateway API path: wait for Programmed, prove the ELB private IP
./scripts/deploy.sh verify-ui            # /ui/ HTML + screenshot through the bastion
./scripts/deploy.sh models --check       # phase 3: what would change
./scripts/deploy.sh models --apply       # phase 3: models + fallbacks, rolling restart
./scripts/deploy.sh models --rollback    # phase 3: undo the last model change
CONFIRM=yes ./scripts/deploy.sh seal     # closing: delete the bastion EIP (no public IP left)
CONFIRM=yes ./scripts/deploy.sh unseal   # re-open for maintenance (new address)
```

`--remote all` does bundle + upload + deploy-app + verify in one go.

The 2026-11-27 run used `preflight -> plan -> apply-infra -> bastion-key ->
deploy-app -> gateway -> mock/models -> verify`; raw headers, timings and
the defects fixed are in `docs/verification-report-2026-11-27.md`. Teardown is
`CONFIRM=yes ./scripts/destroy.sh` after an explicit operator confirmation.

### Phase 3: models and fallbacks

Phase 2 leaves the gateway running with `model_list: []`. `/v1/models` returning
200 with an empty array is the phase-2 exit criterion: database, Redis, auth and
the UI are proven before any provider is involved.

`models.yaml` is the only model source. `store_model_in_db: false` and
`STORE_MODEL_IN_DB=False` are deliberate: with either true, a model created in
the Admin UI lands in the database and the two lists diverge silently - the
drift the three-phase split exists to prevent. Do not flip them back.

`--check` changes nothing and prints added / removed / changed entries plus
fallback changes. `--apply` renders values, runs the same helm path as
`deploy-app`, and snapshots to `$STATE_DIR/models.applied.yaml` (the previous
becomes `models.prev.yaml`, which is what `--rollback` re-applies). A config
change rolls the pods; `maxUnavailable: 0` plus `preStop` keep in-flight streams
alive.

### Closing: seal the stack

Only the bastion ever holds a public IP, so sealing is one switch:
`bastion_eip_enabled`. `./scripts/deploy.sh seal` writes it to
`deploy-inputs.yaml` (never `-var`, or the next plain apply re-creates the EIP),
renders, plans, and - only with `CONFIRM=yes` - applies the two-resource destroy.
It then proves the result: `bastion_public_ip` empty and no `huaweicloud_vpc_eip`
left in state. `unseal` reverses it and assigns a new address.

Seal last, after phase 3 passes. Once sealed, nothing outside the VPC can reach
the gateway or the bastion; `--remote` stages stop working until `unseal`.

### Gateway mode: what Terraform and Helm create

`elb_mode = gateway` changes four things:

1. **Terraform installs the add-on** with `huaweicloud_cce_addon`
   (`template_name = envoy-gateway`, version pin `envoy_gateway_version`,
   default `1.0.52`) and emits `gateway_elb` (inner ELB parameters, including
   `l4_flavor_name = L4_flavor.elb.pro.max`) plus `gateway_envoy_image`
   (`swr.<region>.myhuaweicloud.com/hwofficial/envoy:<tag>`). It creates no ELB.
2. **The chart renders** `Gateway` named `<release>-gateway`, an `HTTPRoute`,
   an `EnvoyProxy` carrying `kubernetes.io/elb.envoy.autocreate`, and an
   `EnvoyExtensionPolicy` with the Lua allow-list. The Envoy image must be the
   SWR string `repository:tag`; the CCE fork rejects the upstream
   `repository`/`tag` object and `docker.io` images.
3. **`./scripts/deploy.sh gateway` waits** for `Programmed=True`, reads
   `.status.addresses[0].value` (the private ELB IP), and proves readiness
   through it. `Programmed=False / AddressNotAssigned` means the Service was not
   created; inspect the controller log, not the ELB console.
4. **The header contract becomes testable.** Use `tests/mock-llm/` (below) and
   assert no `x-litellm-*`, `x-hwc-call-id` present, JSON and SSE both work.

The 2026-11-27 end-to-end run, with raw headers, timings and the four fixes that
were required, is `docs/verification-report-2026-11-27.md`. Read it before
changing the Gateway/Lua code.

### Ingress: the three settings that decide whether it works

`kubernetes.io/elb.autocreate` is immutable and its two subnet fields take
different id types. Getting either wrong looks identical from the outside: the
Ingress has no `ADDRESS` and events show `ELB.8904 get network or subnet info by
elb_virsubnet_ids failed`.

| Setting | Correct value | Wrong value looks like |
|---|---|---|
| `vip_subnet_cidr_id` | Neutron subnet id of the **access** subnet | 404 `subnet ... could not be found` |
| `elb_virsubnet_ids` | VPC **network** id of the access subnet | `ELB.8904` |
| listener port | 80 without a certificate, 443 with one | ELB private IP accepts nothing on the port you probe |
| Service type | **NodePort** (overlay cluster) | pool has zero members, ELB private IP hangs up |

`./scripts/deploy.sh ingress` encodes all four: it compares the live Ingress with
the rendered bundle, deletes and recreates when the immutable annotation drifted,
waits for the ELB private IP, and fails if `/health/readiness` does not answer through it.
`scripts/ingress-apply.sh --check` reports drift and exits 2 without changing
anything — use it before blaming the app.

### Verifying what the operator will see

Pod counts are not evidence that the gateway works: the UI is a Next.js SPA, so
an HTML fetch alone proves nothing either. `./scripts/deploy.sh verify-ui`
fetches `/ui/` through the bastion, opens an ssh tunnel, renders the page with
headless Chrome, and calls readiness plus `/v1/models` with the master key. It
writes `$LITELLM_DEPLOY_HOME/out/verification/litellm-ui.{html,png}` (gitignored).

### Gateway header contract (mock)

`tests/mock-llm/` is a stdlib OpenAI-compatible upstream with two models that
return fixed 200-character JSON and SSE answers. It runs on the LiteLLM image
already in SWR, so it needs no provider and no public egress.

```bash
export KUBECONFIG=/path/to/kubeconfig
./tests/mock-llm/apply.sh
cp models.yaml .local/models.before-mock.yaml
cp tests/mock-llm/models.mock.yaml models.yaml
./scripts/deploy.sh models --apply
export LITELLM_MASTER_KEY="$(terraform -chdir=terraform/examples/cce-ha \
  output -json app_env | jq -r .LITELLM_MASTER_KEY)"
./tests/mock-llm/verify.sh http://<elb-private-ip>:80
```

It asserts: no `x-litellm-*` on JSON/SSE/error, `x-hwc-call-id` present on all
three, both bodies 200 characters, and no LiteLLM signature in the error body.
Restore `models.yaml` and re-run `models --apply` afterwards.

### What `deploy-app` does

1. kubeconfig → bundled (0600);
2. namespace + `litellm-secrets` from Terraform outputs merged with
   `$LITELLM_DEPLOY_HOME/secrets/app.env`;
3. merges `$LITELLM_DEPLOY_HOME/out/helm-values.yaml` (models, fallbacks, resources) with runtime ELB
   config and image via `scripts/render-helm-values.py` — the only place that
   knows how `elb_mode` maps to annotations;
4. `helm upgrade --install --wait`; the migration Job runs as a pre-install /
   pre-upgrade hook, pods run `DISABLE_SCHEMA_UPDATE=true`;
5. smoke test.

A failed migration stops the release; previous pods keep serving.

**Tables are never created by hand.** `apply-infra` leaves an empty database;
step 4's Job runs LiteLLM's bundled Prisma migrations (`litellm
--skip_server_startup`, `DISABLE_SCHEMA_UPDATE=false`) and Helm waits for it
before the Deployment rolls. Do not write SQL, do not import a dump — LiteLLM
validates migration state on startup and will diverge or fail on the next
upgrade. Re-running `deploy-app` is idempotent; `scripts/migrate.sh` exists only
to re-run the Job when a release died after the hook was garbage-collected.

### What `verify` must prove

- `/health/readiness` → `db: connected`
- `/v1/models` lists **both** models
- one real completion succeeds
- **fallback works**: force the primary to fail, confirm the secondary answers
  (smoke tests cannot check this — do it by hand)
- in Gateway mode, no `x-litellm-*` response header, `x-hwc-call-id` present,
  JSON and SSE both return the expected body (see below)

## 4. Failure routing

| Symptom | Action |
|---|---|
| preflight `FAIL` on a CIDR | ask for a private CIDR inside `vpc_cidr`; public is refused |
| `certificate_id` format | operator pasted a name; need the SCM/ELB UUID |
| `version > preset` | point to `docs/upgrade-procedure.md`; rerun with `ACK_UPGRADE=1` only after they confirm |
| `version > max_compatible` | stop; `version-presets.yaml` needs updating with evidence |
| credentials `FAIL` | ask the operator to run `./scripts/creds.sh set` themselves; never accept AK/SK in chat |
| `ssh` to bastion hangs | `bastion_ssh_cidrs` does not include their egress; fix input, re-apply |
| helm cannot reach cluster | you are not on the bastion — use `--remote` |
| Gateway ELB denied, `l4_flavor_name` required | use `elb_l4_flavor_name = L4_flavor.elb.pro.max` (elastic), not the Ingress L7 flavor |
| EnvoyExtensionPolicy `Invalid` / 500 on every route | Lua must use `pairs(headers)`; `forEach()`/`size()` do not exist |
| LiteLLM crash `Item '<model>' is not a dictionary` | `router_settings.fallbacks` must be a list of single-key dicts |
| LiteLLM crash on Redis `127.0.0.1` | remove explicit `REDIS_*` env; they must come from `existingSecret` |
| `ImagePullBackOff` | image never mirrored to SWR (`mirror-image.sh` on the bastion), or the 24h `swr-cred` expired - redeploy to refresh |
| migration job fails | read its logs; do not scale pods to work around it |
| Ingress has no `ADDRESS` | controller has not reconciled; check the ENI quota and that `elb_virsubnet_ids` are real neutron subnet ids |
| destroy blocked by `ELB.8917` | `elb_deletion_protection = true`; set false, apply once, destroy |
| `Security Group rule: conflict in the request` | duplicate rules after de-dup by `(sg_key, direction, protocol, ports, cidr)` |
| `DCS.4872 Do not support security group whitelist` | Redis 5.0/6.0 HA takes no security group; leave it unset |
| Helm `pending-install` lock | `helm uninstall --no-hooks`, delete the leftover Job, reinstall |
| Helm `pending-upgrade`, "another operation in progress" | failed rollout left the release locked; `helm history`, then `helm rollback <release> <last-deployed-revision>`, fix, upgrade again |
| `random_password.salt_key` blocks destroy | full teardown must deliberately lift `prevent_destroy` in `main.tf`, destroy, then restore and commit it; never leave it false |
| KMS wait `unexpected state '4', wanted '2, 5'` | previous destroy scheduled the key for 7-day deletion; the alias now has a random two-digit suffix, so re-create under a new key instead of editing state |
| Gateway `Programmed=False / AddressNotAssigned` | Envoy pod Ready? Then controller log: missing L4 flavor, bad `EnvoyProxy` annotation, or add-on absent. The ELB is created from the Gateway, not Terraform |
| GatewayClass `envoy-gateway` missing | add-on resource failed or was removed; `terraform state show huaweicloud_cce_addon.envoy_gateway[0]`, rerun `apply-infra` |
| `master volumes: SAS is sold out` | no volume field exists on `masters` in provider 1.99.x; move AZ or use `cce.s1.*` |
| readiness `db: disconnected` | RDS SG, password, or the data subnet is not reachable from app |

## 5. Hard constraints

- Internal only: ELB has no EIP; the bastion is the only host that ever has one,
  and `deploy.sh seal` removes it once the deployment is verified.
- Every failure hit in the first end-to-end run is catalogued in
  `docs/deployment-optimizations.md` §22 — check it before inventing a fix.
- Secrets are generated by Terraform into CSMS. Never write them to files, args
  or chat. The bundle's `app.env` is 0600 and never committed.
- `LITELLM_SALT_KEY` is not rotatable once models exist (`prevent_destroy`).
- Never widen a security group, add an EIP, or edit state to "make it work".
  Those are design changes requiring review.
- Models come from `models.yaml` only. The Admin UI is not a model source
  (`store_model_in_db: false`); a model visible there but missing from the file
  means someone broke this rule.
- Callers get tenant keys; the master key stays with ops.
- Data tier stays HA: RDS `.ha` and `redis.ha.` — not single-node, not even in
  tests.

## 6. Iterating on this skill

This file ships inside the repo so it versions with the code. When the flow
changes:

1. change the scripts/docs first;
2. update this file in the same commit;
3. bump `version:` above.

Keep it a **flow + decisions** document. Do not paste command output, rendered
values or environment specifics — those belong in `deploy-inputs.yaml`.
