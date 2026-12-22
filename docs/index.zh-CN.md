> [English](index.md) | **中文**

# 文档地图

从这里开始。本页说明**哪个问题看哪篇文档**，以及仓库里每个文件是干什么的。新增、改名或删除文件时，要在同一个提交里更新[本页英文版](index.md)：当某个脚本、Terraform 模块或文档没有出现在其中时，`scripts/check-docs.py` 会让构建失败。

- 第一次接触本仓库 → 先看 [README](../README.zh-CN.md) 了解是什么、为什么，再看 [docs/architecture.zh-CN.md](architecture.zh-CN.md) 了解整体结构。
- 准备部署 → [docs/sa-checklist.md](sa-checklist.md) → [docs/inputs-guide.md](inputs-guide.md) → [docs/credentials.zh-CN.md](credentials.zh-CN.md) → [docs/deployment.zh-CN.md](deployment.zh-CN.md)。
- 出问题了 → [docs/troubleshooting.zh-CN.md](troubleshooting.zh-CN.md)，然后 [docs/deployment-optimizations.md](deployment-optimizations.md)（现场遇到过的同类故障及修法）。
- 评审设计 → [docs/architecture.zh-CN.md](architecture.zh-CN.md)、[docs/security.zh-CN.md](security.zh-CN.md)、[docs/permissions.zh-CN.md](permissions.zh-CN.md)、[docs/cost.zh-CN.md](cost.zh-CN.md)。
- 升级 LiteLLM → [docs/upgrade-procedure.md](upgrade-procedure.md) 和 `version-presets.yaml`。

## 仓库结构

```
.
├── deploy-inputs.yaml        ← phase 1-2 inputs (infrastructure + baseline)
├── models.yaml               ← phase 3 input (models + fallbacks)
├── version-presets.yaml      ← the validated LiteLLM baseline
├── AGENTS.md                 ← what an automated agent may run (authority)
├── Makefile                  ← thin wrapper over scripts/deploy.sh
├── terraform/
│   ├── modules/              ← 10 reusable modules (no project names inside)
│   └── examples/
│       ├── cce-ha/           ← production: CCE + RDS + DCS + ELB (Ingress or Envoy Gateway)
│       └── vm-single/        ← lab: one ECS, local PostgreSQL/Redis
├── charts/litellm/           ← Helm chart (app only, infrastructure is Terraform)
├── scripts/                  ← the deployment engine (bash + python)
├── docs/                     ← this directory
├── monitoring/               ← AOM alarms, Grafana dashboard, wiring guide
├── secrets/                  ← credential files, examples only in git
└── skills/                   ← agent skill that drives the same scripts
```

## 每个文件及其用途

### 根目录

| 文件 | 职责 |
|---|---|
| `deploy-inputs.yaml` | 唯一的参数文件：项目名、网络、模型、规格、功能开关。由 `scripts/preflight.py` 校验，并据此渲染所有生成产物。 |
| `version-presets.yaml` | LiteLLM `preset` / `max_compatible` / 证据规则。升级门禁读取它；其他任何地方不得硬编码版本号。 |
| `AGENTS.md` | agent 契约：哪些阶段可以无人值守运行、什么是禁止的（没有评审过的 plan 不得 `apply`、不得 `state rm`、不得开公网监听）。 |
| `README.md` / `README.zh-CN.md` | 概览、架构示意、快速开始、验证状态、文档列表。两者必须链接相同的文件（强制检查）。 |
| `CONTRIBUTING.md` | 本地环境准备、`make validate` 覆盖什么、提交和评审规则。 |
| `SECURITY.md` | 如何报告漏洞，以及本设计假定的安全态势。 |
| `CHANGELOG.md` | Keep-a-Changelog 格式的历史；每个用户可见的变更都记在这里。 |
| `LICENSE` | Apache-2.0。 |
| `Makefile` | 每个目标都委托给 `scripts/deploy.sh`；自身没有逻辑。 |
| `.terraform-version` | 固定 Terraform **1.17.0**。1.9.8 在带 checkable objects 的 `-target` 下会 panic；不要降低版本。 |
| `.pre-commit-config.yaml` | 钩子：fmt、validate、shellcheck、文档链接。 |
| `.editorconfig`, `.gitignore` | 编辑器和空白规则；`.gitignore` 同时屏蔽 state、plan、渲染出的 values、`secrets/*.env`、`out/`、`tmp_*.py`。 |

### `scripts/`：部署引擎

| 文件 | 职责 |
|---|---|
| `scripts/deploy.sh` | 入口。阶段：`setup`、`host-check`、`preflight`、`plan`、`apply-infra`、`deploy-app`、`verify`、`bastion-check`、`bastion-key`、`ingress`、`gateway`、`verify-ui`、`all`；`--remote` 通过堡垒机执行集群内阶段。 |
| `scripts/host-check.sh` | 操作机只读检查：Linux/macOS/WSL2、仓库路径、工具链、磁盘、ssh、运行时目录和掩码后的凭据；链接到 `docs/deployment-optimizations.md` 中的现场记录。 |
| `scripts/bastion-check-remote.sh` | 调用 `bastion-check` 时**在堡垒机上**运行：检查 `bash`、`curl`、`tar`、`jq`、`kubectl`、`helm` 和 docker；`--prepare` 在 `deploy-app` 之前安装缺失软件包并下载 kubectl/helm。 |
| `scripts/windows-deploy.ps1` | Windows 原生启动器：验证 WSL2 和发行版、拒绝 `/mnt/c`，然后在 WSL 内运行同一个 `deploy.sh` 阶段。默认执行 `host-check`；见 `docs/windows.md`。 |
| `scripts/windows-setup.ps1` | Windows 11/10 上一次性的 WSL2 初始化：检查版本号、`wsl.exe`、发行版和 WSL1/WSL2；`-Install` 执行提升权限的安装或修复。 |
| `scripts/windows-deploy.cmd` | 给无法直接调用 PowerShell 的 agent 用的 `cmd.exe` 垫片；委托给 `windows-deploy.ps1`。 |
| `scripts/preflight.py` | 校验 `deploy-inputs.yaml`（网段、TLS、区域、模型、版本门禁）并**渲染** `out/`：tfvars、Helm values、bundle。参数变成产物的唯一位置。 |
| `scripts/apply-stream.py` | 把 `terraform apply -json` 渲染为逐资源的实时进度（开始、每 10 秒的 `apply_progress`、耗时、错误），归档 `$LITELLM_DEPLOY_HOME/out/apply-timeline.jsonl`，打印最慢的资源。与 `apply-infra` 相同的 plan 门禁。 |
| `scripts/apply-staged.sh` | 按依赖顺序 apply（edge → data → compute → cache → ops），让慢和高风险部分尽早失败，计费资源放最后。 |
| `scripts/remote-deploy.sh` | 打包 values + chart + Secret + kubeconfig，上传到堡垒机，在那里运行 helm。子命令：`bastion-check [--prepare]`、`deploy`、`verify`、`exec`、`put`、`cleanup`。机密按命令流式传输，从不存放在堡垒机上。 |
| `scripts/render-helm-values.py` | 把 `$LITELLM_DEPLOY_HOME/out/helm-values.yaml` 与运行时的 ELB/镜像设置合并。唯一知道 `elb_mode` 如何映射到 Ingress 注解的地方。 |
| `scripts/ingress-apply.sh` | 收敛 CCE ELB Ingress：比较线上与渲染结果，不可变的 `elb.autocreate` 漂移时删除重建，等待 ELB 私网 IP，证明 readiness。`--check` 报告漂移并以 2 退出。 |
| `scripts/gateway-apply.sh` | Gateway API 版本：等待 `Programmed`，从 Gateway 状态读取 ELB 私网 IP，证明 readiness。不删除重建，因为 Gateway 没有不可变注解。未 Programmed 时 `--check` 以 2 退出。 |
| `scripts/verify-ui.sh` | 操作者视角的证明：经堡垒机抓 `/ui/` HTML、无头 Chrome 截图，用主密钥请求 readiness 和 `/v1/models`。 |
| `scripts/smoke-test.sh` | 对可达的网关做 liveness、readiness、模型列表、可选的 chat completion 检查。 |
| `scripts/verify-error-shield.sh` | 断言错误响应不带 `x-litellm-*` 头和 `litellm.<Class>:` 前缀。 |
| `scripts/verify-headers.sh` | 断言 Gateway API 路径上的 Envoy 响应头白名单：没有 `x-litellm-*`/`llm_provider-*`、有 `x-hwc-call-id`、分块 SSE 完整。 |
| `scripts/migrate.sh` | 仅应急：发布在 Helm 回收 hook 之后挂掉时重跑迁移 Job。 |
| `scripts/mirror-image.sh` | 把上游 LiteLLM 镜像拉到同区域 SWR（**在堡垒机上**运行，不要在笔记本上）。 |
| `scripts/push-image.sh` | `preflight-network.sh` → 带 `pipefail` 推送 → 校验 manifest 存在。裸写 `docker push | tail` 曾经掩盖过一次被拒绝的推送。 |
| `scripts/preflight-network.sh` | 任何推送或大量传输之前：DNS、TCP 443、仓库握手、**认证**、磁盘空间。 |
| `scripts/creds.sh` | AK/SK 生命周期：`set`（隐藏输入，0600 文件）、`status`、`load`、`check`、`clear`。凭据从不出现在参数或聊天里。 |
| `scripts/handoff.py` | 客户数据生命周期：`show`、`scrub`（先备份，再清除所有客户值）、`check`。每次测试后运行。 |
| `scripts/resolve-az.py` | 选择可用区（策略 + 偏好顺序，对照账号验证），写入 tfvars。 |
| `scripts/resolve-cce-version.py` | 解析区域实际接受哪些 CCE Kubernetes 小版本（公告生命周期表 + 反向探测），写入最新的商用版本。 |
| `scripts/check-cce-versions.py` | 独立地用公告复核固定的 CCE 版本；preset 落后时返回非零。 |
| `scripts/check-permissions.sh` | 只读探测：该身份能否看到部署需要的服务？不能时打印 `docs/permissions.md` 中的角色清单。 |
| `scripts/check-docs.py` | 保证文档可信：链接可解析、两份 README 一致、已删除的概念不再出现、每个脚本/模块/文档都列在本页。 |
| `scripts/check-monitoring.py` | 校验 `monitoring/`：告警指标在看板中存在、JSON 可解析、链接可解析。 |
| `scripts/lint.sh` | `make validate` 和 CI 使用的离线校验链：fmt、validate、helm lint/template、shellcheck、文档、监控。 |
| `scripts/inputs-table.py` | 把 `deploy-inputs.yaml` 打印成填写表（Markdown 或 CSV），便于贴到工单或聊天。 |
| `scripts/destroy.sh` | 销毁某个示例；要求 `CONFIRM=yes`，因为它会删除数据库和盐密钥。 |
| `scripts/bootstrap.sh` | 工具链检查：打印仓库要求的版本以及实际找到的位置。 |
| `scripts/set-input.py` | 只设置 `deploy-inputs.yaml` 中的一个值而不动其他内容（供 `seal`/`unseal` 使用）；改文件优于 `-var`，后者会被下一次 apply 撤销。 |
| `scripts/fill-inputs.sh` | 第 1 阶段的填空题：只问 project_name / owner / bastion_ssh_cidrs / swr_org，校验后只改 `deploy-inputs.yaml` 这四行；`--show` 只看，`--yes` 非交互。 |
| `scripts/models-diff.py` | 第 3 阶段：打印已应用快照与 `models.yaml` 之间新增 / 删除 / 变更的模型和 fallback；改名标记为破坏性变更。不访问任何系统。 |
| `scripts/install-tools.sh` | 安装 `bootstrap.sh` 报告缺失的工具：terraform/helm/kubectl 装到 `~/.local/bin`（无需 sudo），jq/curl/unzip/python3 走 apt/dnf/brew。`--check` 只报告，`DRY_RUN=1` 打印命令。拒绝 Git Bash 并指向 WSL2。 |
| `scripts/deploy-app.sh` | 兼容垫片；应用部署路径在 `deploy.sh`。保留它是为了不让旧手册失效。 |
| `scripts/lib.sh` | 共享辅助函数：日志、脱敏、重试、kubeconfig 处理。 |

### `terraform/modules/`：十个模块，内部不含项目名

| 模块 | 创建什么 | 说明 |
|---|---|---|
| `maas-network` | VPC、四个子网（access/app/data/ops）、安全组及规则、ELB 客户端白名单（VPC IP 地址组）、可选 NAT + EIP | 仅 `model_endpoint_mode = nat` 时有 NAT；每条规则都从网段参数推导 |
| `cce` | CCE 集群（`overlay_l2`）、跨可用区工作节点、节点安全组规则 | 集群版本来自解析器；`is_ha_cluster` 由规格推导 |
| `elb` | 独立 ELB + 可选证书 + EIP | 仅 `elb_mode = standalone`；默认路径由 Ingress 拥有 ELB |
| `postgres` | RDS PostgreSQL HA 实例 + 应用数据库 | 强制 `rds.*.ha`，preflight 拒绝单节点 |
| `redis` | DCS Redis HA 实例 | Redis 5/6 HA 不接受安全组；模块不设置 |
| `bastion` | 一台 ECS + EIP、cloud-init 初始化 | 唯一有公网地址的主机；只装 kubectl + helm |
| `observability` | LTS 日志组/流、CES 告警、SMN 主题和订阅 | 告警需显式启用：指标名因区域而异 |
| `vpcep` | ModelArts / MaaS 的 VPC 终端节点 | 经私网端点访问模型时使用 |
| `vpn` | 客户网关 + VPN 网关 | 可选混合云连接 |
| `naming` | 名称和标签 locals（`<project>-maas-<component>`） | 不创建资源；命名集中在一处 |

### `terraform/examples/`

| 路径 | 职责 |
|---|---|
| `cce-ha/` | 生产示例：连接各模块、持有 tfvars、导出 `deploy.sh` 使用的值。 |
| `vm-single/` | 实验示例：一台带本地 PostgreSQL 和 Redis 的 ECS。明确不是高可用，仅供评估。 |

### `charts/litellm/`：仅应用

| 文件 | 职责 |
|---|---|
| `Chart.yaml`, `values.yaml` | chart 元数据和默认值（1 vCPU / 4 GiB、探针、拓扑打散）。 |
| `templates/deployment.yaml` | 网关 Deployment；`DISABLE_SCHEMA_UPDATE=true`，以非 root 运行。 |
| `templates/migration-job.yaml` | 应用 LiteLLM 内置 Prisma 迁移的 pre-install/pre-upgrade hook。 |
| `templates/configmap.yaml` | 从参数渲染的单文档 `config.yaml`（模型、fallback、路由设置）。 |
| `templates/ingress.yaml` | 带 `elb.autocreate` 注解的 CCE ELB Ingress（`ingressClassName: cce`）。 |
| `templates/gateway.yaml`, `templates/httproute.yaml` | Gateway API 路径（CCE Envoy Gateway 插件）：Gateway 监听器加到 Service 的 `/` 路由；与 Ingress 互斥。 |
| `templates/envoyextensionpolicy.yaml`, `files/response_headers.lua` | Envoy Lua 白名单，丢弃所有未列出的响应头，并把 `x-litellm-call-id` 改名为 `x-hwc-call-id`。 |
| `templates/service.yaml` | ClusterIP/NodePort Service；外部访问归 Ingress。 |
| `templates/hpa.yaml`, `pdb.yaml` | 可选自动扩缩容和中断预算。 |
| `templates/serviceaccount.yaml`, `_helpers.tpl`, `NOTES.txt`, `.helmignore` | 身份、模板辅助、安装提示、打包排除。 |

### `docs/`

| 文档 | 内容 |
|---|---|
| `index.md` | 本地图：什么时候读什么，以及每个文件是干什么的。 |
| `docs/repository-map.md` | 每个受跟踪文件的用途和调用方；删掉了什么以及原因。 |
| `docs/architecture.md` | 组件、故障域、请求链路、网段划分、升级流程。 |
| `architecture.png` / `architecture.zh-CN.png` / `architecture.drawio` / `architecture.zh-CN.drawio` | 渲染好的拓扑图（部署时状态），嵌在两份 README 中；`.drawio` 是可编辑源文件（diagrams.net）。改源文件后重新导出两张 PNG，见 `docs/architecture.md`。 |
| `docs/deployment.md` | 前置条件、IAM、凭据、逐步部署、每个阶段证明什么。 |
| `docs/windows.md` | Windows/WSL2 环境、PowerShell wrapper、Hermes/DeepSeek 接入、环境检查顺序。 |
| `docs/operations.md` | 扩缩容、升级、回滚、备份恢复、密钥轮换、日常检查。 |
| `docs/security.md` | 机密、网络、TLS、镜像验签、IAM、谁可以调用网关。 |
| `docs/permissions.md` | 每个阶段需要的 IAM 角色、最小自定义策略、CCE 委托注意事项。 |
| `docs/sa-checklist.md` | 可勾选的规划清单：网络、出网、数据、加密、上线。 |
| `docs/inputs-guide.md` | 每个参数怎么填；模型写在 `models.yaml`（第 3 阶段）。 |
| `docs/prompts.md` | 三阶段各一段可直接粘贴的提示词（参数确认 / 基础设施与基线 / 导入模型），含每阶段的验收标准和禁止事项。 |
| `docs/phase1-inputs.md` | 第 1 阶段：四个必须填的项、换 region 要连带改的项、其余默认值为什么可信，附可粘贴提示词。 |
| `docs/credentials.md` | 提供 AK/SK 的四种方式、磁盘上留下什么、四种失败情况，以及如何证明已清除。 |
| `docs/manual-deployment.md` | 不允许用 Terraform 时的控制台操作步骤。 |
| `docs/upgrade-procedure.md` | 版本升级在 `ACK_UPGRADE=1` 之前实际要求做什么。 |
| `docs/troubleshooting.md` | 现象 → 原因 → 处理，包括会卡住拆除的四种情况。 |
| `docs/error-sanitization.md` | 从错误响应体和响应头中去除 LiteLLM 特征，附实测前后对比。 |
| `docs/deployment-optimizations.md` | 真实部署的现场记录：22 个问题的现象、根因、修法。 |
| `docs/verification-report-2026-11-27.md` | Envoy Gateway 端到端运行：证据、耗时、修复的缺陷、注意事项、下次耗时估计。 |
| `docs/cost.md` | 资源清单、参考价格、降本手段。 |
| `docs/huaweicloud-regions.md` | 区域、端点、可用区特例、规格编码。 |
| `docs/modelarts-intranet.md` | 通过私网端点调用 ModelArts。 |

### `monitoring/`、`secrets/`、`skills/`

| 路径 | 职责 |
|---|---|
| `monitoring/README.md` | 日志如何进 LTS、指标如何进 AOM、Grafana 如何在 VPC 内从 AOM 拉取。 |
| `monitoring/alerting-rules.yaml` | AOM 告警规则：可用性、延迟、错误率、饱和度。 |
| `monitoring/grafana-dashboard.json` | 对接 AOM 兼容 Prometheus 端点的看板。 |
| `tests/mock-llm/` | 双模型 mock 上游（JSON + SSE，200 字符）、清单和 `verify.sh`；不依赖真实 provider 即可证明路由和响应头契约。 |
| `secrets/README.md` | `$LITELLM_DEPLOY_HOME/secrets/app.env` 和 `$LITELLM_DEPLOY_HOME/secrets/hw.env` 里放什么，什么绝不能提交。 |
| `secrets/app.env.example` | provider API 密钥模板（写 `api_key_env` 变量名，绝不写密钥本身）。 |
| `secrets/hw.env.example` | AK/SK 模板；由 `scripts/creds.sh set` 填写，绝不手工编辑。 |
| `skills/litellm-huaweicloud-deploy/SKILL.md` | agent skill：同一流程、背后的决策和故障路由。用 `make skill-install` 安装。目录名必须等于 frontmatter 的 `name`；description 的触发语放在前 60 个字符内且总长小于 260，三项都由 `scripts/check-docs.py` 强制，使该文件始终能被 `npx skills` 和 Hermes 安装。 |

## 生成文件，绝不提交

由 `scripts/preflight.py` 和部署阶段写出；全部已 gitignore。

| 路径 | 由谁生成 | 内容 |
|---|---|---|
| `out/terraform.tfvars` | preflight | 从 `deploy-inputs.yaml` 推导的模块输入 |
| `$LITELLM_DEPLOY_HOME/out/helm-values.yaml` | preflight | 模型、fallback、资源、镜像 |
| `out/bundle.tar.gz` | `--remote` | 给堡垒机的 chart + values + Secret + kubeconfig |
| `terraform/examples/cce-ha/tfplan` | `plan` | `apply-infra` 使用的已保存 plan |
| `$LITELLM_DEPLOY_HOME/out/verification/` | `verify-ui` | `litellm-ui.html`、`litellm-ui.png` 证据 |
| `$LITELLM_DEPLOY_HOME/secrets/hw.env`, `$LITELLM_DEPLOY_HOME/secrets/app.env` | `creds.sh`、操作者 | 真实凭据（0600，已 gitignore） |

## 保持本页准确

- 新脚本、模块或文档出现在上面之后才算完成。
- `scripts/check-docs.py` 强制这一点：`scripts/*`、`terraform/modules/*` 和 `docs/*.md` 必须在此被引用，两份 README 必须链接相同的文档。
- 描述**职责**，而不是当前的实现细节。文件的工作变了，就改它那一行。
