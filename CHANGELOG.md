# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- LTS: container stdout/stderr of every namespace is collected by Terraform (`huaweicloud_lts_cce_access` into a new app stream, host group `k8s-log-<cluster ID>`). No console step remains in `monitoring/README.md`.
- `./scripts/deploy.sh elb-logs` (`make elb-logs`): ingress mode binds the Ingress-created ELB's access log to LTS. Terraform finds the ELB by its fixed name, so later applies keep the binding and re-bind a re-created Ingress. `destroy.sh` removes the binding before the Ingress goes. Gateway mode has no ELB access log (layer-4 ELB); its request log is Envoy's stdout.
- `observability` output: `lts_app_stream_id`, `elb_access_log_bound`.
- Gateway mode can serve HTTPS 443 (optional, off by default): set the Terraform variable `gateway_tls_csms_secret_name` to a CSMS secret holding `{"certificate", "private_key"}` PEM JSON. `deploy-app` (local and `--remote`) creates the `litellm-gateway-tls` kubernetes.io/tls Secret from it and the renderer switches the Gateway listener to HTTPS 443; without it the Gateway stays HTTP 80. The key reaches the bastion only through the per-command tmpfs stream.

### Changed

- Docs: Chinese translations (`docs/*.zh-CN.md`) for the 15 English-only documents, and the "What gets created" table in `README.zh-CN.md`.
- Terraform default worker flavor is `x1.8u.16g` (was `c7.xlarge.4`, whose 4 cores cannot fit the 1 vCPU gateway pod after CCE system pods). `resolve-az.py` now reads `node_flavor` from `deploy-inputs.yaml` (it read a key that does not exist and checked AZ stock for `c7.xlarge.2`).
- Docs: worker node size is stated consistently as 8C16G (`x1.8u.16g` in the verified run); `deployment-optimizations.md` no longer marks the 4-core `c7.xlarge.4` as adopted, and `values.yaml`/`sa-checklist.md` follow. Egress is described as "none by default, optional NAT or VPC endpoint" in README (en/zh) and `architecture.md`.
- Terraform `tls_mode` defaults to `none` and `enable_https` to `false`, matching `deploy-inputs.yaml`: HTTP 80 until a certificate is configured, then HTTPS 443.
- `deploy-inputs.yaml` `log_backend` help now says what `lts` actually configures per `elb_mode`.
- IAM policy in `docs/permissions.md` adds `lts:topics:*` (host groups, access configs).

### Documentation

- Architecture diagrams (English and Chinese) redrawn in Huawei Cloud Landing Zone network and security zones (no account boundaries): enterprise-side ER, CFW and DMZ VPC drawn dashed, the gaps between this code and a Landing Zone layout in a red box, port rule "certificate → 443, none → 80" for every entry mode, LTS wiring as now automated. `docs/architecture.md` explains the zones and maps each element to its source; stale "Gateway HTTP only" sentences corrected.
- Architecture diagrams (English and Chinese, `.drawio` + PNG) brought in line with the code: entry ports per mode (Ingress HTTPS 443, Gateway HTTP 80), pod API :4000 and metrics :4001 off the Service, NetworkPolicy, Envoy data plane with `/metrics` → 404, bastion with no secrets at rest, optional NAT (only `model_endpoint_mode = nat`) and VPN, the operator's SSH path. Title carries a date instead of "latest". `docs/architecture.md` lists what each element is checked against.
- Removed the unreferenced draft flow chart `diagrams/litellm-gateway-4c77d3e9.drawio` (it pointed at an outdated credentials path).

### Security

- Bastion no longer stores secrets: `remote-deploy.sh` streams `app.env`, the SWR pull credential and the kubeconfig over each SSH command into a 0700 tmpfs directory that is removed when the command exits. `push` uploads only values, chart and scripts and wipes bundles left by older versions; new `remote-deploy.sh cleanup` removes the bundle.
- `/metrics` access control: the `prometheus` callback now runs on a dedicated port (`metrics.port`, 4001) that is not on the Service; `require_auth_for_metrics_endpoint: true` on the API port; the Envoy Lua filter answers 404 for `/metrics` in gateway mode; a NetworkPolicy lets only the scraper namespaces/CIDRs reach the metrics port. Pod scrape annotations point at 4001 `/metrics/`.
- Container drops all Linux capabilities and uses the `RuntimeDefault` seccomp profile.
- vm-single: `allowed_ingress_cidrs` defaults to `[]` and rejects `/0`.
- Bastion egress: two single-port rules (80, 443) instead of the 80-443 range.

### Fixed

- `make destroy` no longer sets `CONFIRM=yes` itself; it needs `make destroy CONFIRM=yes`, and `destroy.sh` checks it before loading credentials.
- The migration hook pod no longer carries the Service/PDB selector labels, so it stops receiving traffic during `helm upgrade` and no longer counts towards the PDB.
- Docs: Terraform floor is 1.17 (README badge, deployment toolchain table); orphaned `storeModelInDb` comment moved to an explicit value.

### Added

- `./scripts/deploy.sh setup`: one-command onboarding that installs missing tools (announced, `DRY_RUN=1` supported) and then runs `host-check`; `lib.sh` puts `~/.local/bin` on PATH so no re-login is needed.
- `scripts/windows-setup.ps1`: one-time Windows 11/10 WSL2 bootstrap (`-Install` runs the elevated install/repair).
- `scripts/windows-deploy.ps1` (+ `.cmd` shim) + `docs/windows.md`: native-Windows launcher for WSL2 (checks `wsl.exe`, distro, `/mnt/c` and the repo path, forwards the stage to Bash) plus Hermes/DeepSeek integration guidance.
- `./scripts/deploy.sh host-check`: read-only local environment gate (Linux/macOS/WSL2, `/mnt/c` checkout, toolchain, disk, ssh, runtime home and masked credentials) with links to the field-tested environment notes.
- `./scripts/deploy.sh bastion-check [--prepare]`: checks the bastion for kubectl/helm/curl/tar/jq and optional docker; `--prepare` pre-downloads/installs missing tools before `deploy-app`. The skill and deployment docs now state the Windows/WSL2 and bastion scope explicitly.
- `scripts/gateway-apply.sh` + `./scripts/deploy.sh gateway`: the Gateway API
  equivalent of the `ingress` stage. Waits for `Programmed`, reads the ELB private IP
  from the Gateway status (the add-on creates the ELB, not Terraform), proves
  readiness through it, and warns when the header allow-list policy is missing.
  `--check` exits 2 on drift.
- ELB private IP discovery in `verify`, `verify-ui` and the remote bundle now tries the
  Gateway first and falls back to the Ingress, so one set of commands works for
  both entry points.
- `charts/litellm/files/response_headers.lua` + `templates/envoyextensionpolicy.yaml`:
  an Envoy Lua allow-list for response headers on the Gateway API path. Every
  header not listed is dropped (including all `x-litellm-*` and the upstream
  `llm_provider-*` passthrough), `x-litellm-call-id` is renamed to
  `x-hwc-call-id`, and the HTTP framing headers are kept so SSE stays chunked.
- `templates/gateway.yaml` + `templates/httproute.yaml` and a `gateway:` values
  block: the chart can render a Gateway API entry point (GatewayClass
  `envoy-gateway`, CCE Envoy Gateway add-on) instead of the CCE ELB Ingress.
  Off by default; enabling it skips `templates/ingress.yaml`.
- `scripts/verify-headers.sh`: proves the allow-list on a reachable gateway —
  no signature headers, `x-hwc-call-id` present, Content-Type kept, SSE still
  chunked.
- Bastion bootstrap now skips `kubectl`/`helm` when a private IMS image already
  carries them, and downloads helm from the Huawei Cloud mirror first
  (`get.helm.sh` remains the fallback). The new `bastion_image_name` input
  points at that image, so a repeatable deployment does not wait on
  `dl.k8s.io` at boot.
- `tests/mock-llm/`: a stdlib OpenAI-compatible mock upstream with two models
  (fixed 200-character JSON and SSE answers), manifests, a model file, and
  `verify.sh`. It reuses the LiteLLM image already in SWR, so gateway header
  verification needs no provider and no public egress.
- `scripts/apply-stream.py` + `./scripts/deploy.sh apply-stream`: renders
  Terraform's machine-readable stream (`apply_start` / `apply_progress` every
  ~10 s / `apply_complete` with elapsed) as live per-resource progress, archives
  the timeline to `$LITELLM_DEPLOY_HOME/out/apply-timeline.jsonl`, and prints the slowest resources.
  Same saved-plan gate as `apply-infra`; `--replay` re-renders a past run and
  `--heartbeat` distinguishes slow from wedged.
- `docs/index.md` - the authoritative file map: what every script, module and
  document is for, and which document answers which question. Pointed at from
  both READMEs and from the agent skill.
- `scripts/check-docs.py` now fails when a script, a Terraform module or a
  document is missing from `docs/index.md`, so the map cannot rot silently.

- `elb_mode = gateway` selects the CCE Envoy Gateway path end to end: the
  renderer emits `gateway.enabled`, an HTTP listener on 80 and the
  response-header allow-list; Terraform creates no ELB. This is the only mode
  where the Envoy Lua filter is active, because the CCE ELB Ingress path never
  runs Envoy. HTTP-only until the Gateway learns to read a `kubernetes.io/tls`
  Secret; the add-on's ELB is not covered by the Ingress access-control
  annotations. The add-on itself is installed in the same apply via
  `huaweicloud_cce_addon` (conditional on `elb_mode = gateway`, pinned by
  `envoy_gateway_version`), so no console step is needed. The Gateway is named
  `<release>-gateway` (the add-on names its data-plane Service/Deployment after
  the Gateway, which collided with the LiteLLM workload), and the chart renders
  an `EnvoyProxy` with the internal-ELB annotation and the add-on's hwofficial
  Envoy image instead of the unreachable `docker.io` default.

### Removed

- Twenty `tmp_probe_*.py` / `tmp_parse_bulletin.py` investigation scripts from
  the repository root. Their findings live in `docs/deployment-optimizations.md`
  and `scripts/resolve-cce-version.py`; `/tmp_*.py` is gitignored from now on.

### Fixed

- Envoy Gateway ELB creation now asks for an **L4** flavor
  (`L4_flavor.elb.pro.max`, elastic) instead of an L7 flavor. The data plane is
  a TCP `LoadBalancer` Service; CCE rejects it with
  `l4_flavor_name/l4_flavor_id field must be specified` otherwise.
- The Lua response allow-list now iterates with `pairs(headers)`. `forEach()` and
  `size()` are not callable in Envoy's header map; a policy using them fails
  validation and Envoy Gateway serves 500 for every route.
- `router_settings.fallbacks` is rendered as a list of single-key dictionaries,
  the shape LiteLLM expects. A YAML mapping crashed the proxy with
  `ValueError: Item '<model>' is not a dictionary`.
- The chart no longer pins `REDIS_HOST=127.0.0.1` in the Deployment env. That
  explicit value overrode the real host in `litellm-secrets`; once models
  enabled the cache, LiteLLM exited 3 at startup.
- KMS key aliases end in a two-digit random suffix, so a test stack re-created
  under the same `project_name` does not collide with a key still in the
  7-day pending-deletion window (`unexpected state '4'`).
- `client_cidrs` / `admin_cidrs` now actually restrict who can reach the gateway.
  They are rendered as an ELB listener allow-list (`kubernetes.io/elb.acl-id`,
  `acl-status`, `acl-type`) backed by a VPC IP address group exposed as
  `terraform output client_acl_id`. The previous security-group rules were inert:
  Huawei Cloud does not filter the load balancer's private IP with subnet ACLs,
  and a CCE-created ELB never attached that group. The unused `elb` security
  group is removed, so the first plan after upgrading deletes it.

- CI pinned Terraform 1.9.8 while `versions.tf` requires >= 1.17.0; the workflow
  would have failed on every push. It now matches `.terraform-version`.
- The README "Validation status" claimed no cloud credentials were ever used and
  that a live apply was unverified. That stopped being true: it now separates
  offline checks from the one end-to-end run in `cn-southwest-2` and from what is
  still unverified (other regions, TLS, VPCEP models, alarm firing).
- `scripts/apply-staged.sh` - applies the stack in dependency order (edge, data,
  compute, cache, ops) so the risky and slow pieces fail early and metered
  resources come last.
- `scripts/preflight-network.sh` - DNS, TCP, registry handshake, **authentication**
  and disk checks that must pass before any push or bulk transfer.
- `scripts/push-image.sh` - preflight, push with `pipefail`, then verify the
  manifest exists at the destination. A bare `docker push ... | tail` reports the
  exit status of `tail`, which once hid a rejected push.
- `docs/deployment-optimizations.md` - the field notes from the first real
  deployment: issues with symptom, root cause and fix (22 sections today).

### Changed

- READMEs, `docs/architecture.md`, `docs/security.md` and the architecture
  diagrams now describe both entry-point modes (CCE Ingress and Envoy Gateway),
  the current `/21` VPC, `cce.s2.large` / `x1.8u.16g` defaults, the Gateway
  header contract and its ACL/TLS limitations. Added
  `docs/architecture.zh-CN.drawio` as the editable Chinese source and refreshed
  both PNGs.

- **Container network is now `overlay_l2`** (VXLAN tunnel, `172.16.0.0/16`, /28
  blocks per node) instead of `vpc-router`. Pod IPs are no longer VPC-routable,
  so the data subnet admits the app subnet only and the generated `pod_cidr`
  security-group rules are gone (they never matched). The plan now rejects a
  container CIDR that overlaps the VPC or the service range `10.247.0.0/16`.
- **The ELB is created by the CCE Ingress controller** (`elb_mode = ingress`,
  default) from `kubernetes.io/elb.autocreate`: dedicated, `type: inner`, L7,
  private IP in the access (front) subnet, backends in the app subnet. Terraform no
  longer creates an ELB; `terraform output gateway_url` is empty in this mode
  and the private IP is read from the Ingress status. `elb_mode = standalone` keeps the
  Terraform-owned ELB for non-CCE consumers.
- `scripts/render-helm-values.py` is the single place that maps `elb_mode` to
  chart values; `deploy.sh` and `remote-deploy.sh` both call it instead of
  carrying two copies of the ELB annotations.
- `docs/architecture.html` replaces the Archify/drawio artifacts and is
  generated by `scripts/draw-architecture-html.py` (`make arch`). Stale diagrams
  were the reason the picture disagreed with the network model twice.

### Fixed

- `cce.s1.*` clusters no longer receive a `masters` block (the API rejects a
  three-master block on a single-master flavor); the block is driven by the
  flavor, not by the AZ count.
- `elb_deletion_protection` is exposed and defaults to false, and
  `scripts/destroy.sh` now refuses to start instead of failing mid-teardown with
  `ELB.8917` while the load balancer keeps billing.
- `elb_vip_address` is a real variable now; it was mapped from
  `gateway_private_ip` but never declared, so the value was silently dropped.
- `admin_cidrs` must cover the ops and the access subnet; preflight flags it,
  because the symptom is a hang, not a 403.
- **ELB could not be created** (`subnet ... could not be found`): the v3 API wants
  the neutron subnet id, not the VPC subnet id. The network module now exports
  `app_subnet_neutron_id`.
- **Worker node disks**: GPSSD2 requires explicit IOPS and throughput; the
  bastion stays on GPSSD because `huaweicloud_compute_instance` exposes neither.
- **Node volume encryption** is now opt-in (`encrypt_node_volumes`): CCE validates
  the key through the cluster agency, which lacks KMS rights and fails with
  `EVS.2264 get Agency's token failed`.
- **Worker password format** - CCE needs three character classes and a limited
  special set, otherwise `Unexpected initial node password format`.
- **DCS could not attach a security group** (`DCS.4872`): Redis 5.0/6.0 rejects it;
  only Memcached and Redis 3.0 accept one.
- **Migration Job referenced a ServiceAccount that did not exist yet** - it is a
  pre-install hook, so it now uses the namespace default SA.
- **`existingSecret` was never passed to helm**, so every install died in the
  template with `existingSecret is required`.
- **Pods could not reach PostgreSQL** (`P1001`): overlay pods use the container
  CIDR `172.16.0.0/16`, which the data security group did not allow.
- **All replicas landed in one AZ**: the zone spread constraint was
  `ScheduleAnyway`. It is now `DoNotSchedule`.

### Changed

- **Operations subnet.** The VPC is now a fixed `/21` carved by `cidrsubnets`
  into access/app/data/ops `/24`s plus a VPCE `/26`. The bastion moved out of
  the access subnet into its own ops subnet, which may reach the ELB, PostgreSQL,
  Redis and the CCE API; pods still cannot reach the data layer. A subnet whose
  CIDR does not match the carved slot now fails at plan time instead of halfway
  through an apply.
- **Credentials have one home.** AK/SK live in `$LITELLM_DEPLOY_HOME/secrets/hw.env` (gitignored,
  `chmod 600`) written by `scripts/creds.sh`; exported variables still win, so CI
  needs no file. The docs no longer tell anyone to `export` secrets by hand.
- **Model schema.** `provider` is gone (it never existed in code); `model`
  accepts both `glm-5.3` and `openai/glm-5.3` without producing
  `openai/openai/...`. `api_key_env` names are derived from the model name with
  the version stripped (`deepseek-v4.1-flash` → `DEEPSEEK_API_KEY`).
- `lint.sh` no longer discards `terraform init`/`validate` output: a syntax error
  used to surface only as the word `FAILED`.
- One deployment implementation: `deploy-app.sh` is a shim over
  `deploy.sh deploy-app`. The previous duplicate read a removed output and
  skipped the rendered model list, producing a gateway with no models.
- `deploy.sh --remote` runs in-cluster stages on the bastion; a machine outside
  the VPC cannot reach the CCE API or the private ELB.
- Documentation consolidated: one canonical flow (`docs/deployment.md`), one
  checklist (`docs/sa-checklist.md`), one index in the READMEs.
- The flow ships as an agent skill in `skills/litellm-huaweicloud-deploy`,
  symlinked into `~/.hermes/skills` by `make skill-install`.

### Added

- `scripts/creds.sh`: the AK/SK lifecycle (`set`, `status`, `load`, `check`,
  `clear`) against a single file.
- `scripts/handoff.py`: `form` (what to send a customer and where each value
  goes), `models` (apply `name | api_base | api_key | model` rows),
  `status`, `check`, `scrub` (back up, then restore placeholders).
- `scripts/check-cce-versions.py`: compares the live CCE version list (SDK) and
  vendor doc pages against `version-presets.yaml:cce`.
- `scripts/draw-architecture-html.py`: generates the single-file architecture diagram (inline SVG, no CDN); replaced the Archify/drawio pipeline, which drifted
  with `deploy-inputs.yaml`.
- `monitoring/`: AOM alert rules, Grafana dashboard, wiring guide.
- `docs/sa-checklist.md`: solution-architect planning checklist.
- `scripts/check-docs.py`: fails on removed concepts, broken links and README
  drift; `scripts/check-monitoring.py`: validates alert rules and their runbook
  anchors.
- `scripts/remote-deploy.sh`: bastion bundle/push/exec.

### Removed

- `scripts/preflight.sh`, `scripts/deploy-infra.sh`, `scripts/bastion-exec.sh`
  (superseded by `deploy.sh`, `remote-deploy.sh`).
- `doc-forlearn01.txt` (external draft, not part of this project).

## [0.1.0] - 2026-10-24

Initial public release.

### Added

- Terraform modules: `network`, `postgres`, `redis`, `cce`, `elb`,
  `observability`, `vpn`, `vpcep`, validated against
  `huaweicloud/huaweicloud` 1.99.1.
- `examples/cce-ha`: CCE cluster with three control-plane masters, one node pool
  per AZ, RDS PostgreSQL 16 primary/standby, DCS Redis 7 primary/standby,
  dedicated ELB with elastic L7 flavor, NAT egress, KMS encryption, CSMS
  secrets, LTS access logs, optional VPN gateway and ModelArts VPC endpoint.
- `examples/vm-single`: single-ECS lab tier with Docker, local PostgreSQL and
  Redis, driven by cloud-init.
- Helm chart with a pre-install/pre-upgrade migration Job, readiness/liveness/
  startup probes, PodDisruptionBudget, topology spread across zones and hosts,
  rolling update with `maxUnavailable: 0`, and CCE ELB Service annotations.
- Deployment scripts: infra deploy, app deploy (secrets from Terraform outputs
  plus an optional provider env file), break-glass migration, smoke test, SWR
  image mirroring, destroy.
- Production LiteLLM configuration: Redis-backed router and cache, batched spend
  writes, bounded connection pool, trusted proxy ranges.
- Documentation: architecture, deployment, operations, security, cost,
  troubleshooting, ModelArts private access, Huawei Cloud region/AZ reference.
- CI validating Terraform, the chart, script linting, config drift and secrets.

### Pinned

- LiteLLM `v1.106.3`.
- Terraform provider `huaweicloud/huaweicloud` `~> 1.99` (1.99.1 at release).
