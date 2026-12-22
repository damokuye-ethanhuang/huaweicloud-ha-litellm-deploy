> [English](repository-map.md) | **中文**

# 仓库地图：每个文件及其使用者

受版本跟踪的文件共 170 个。下面每一行回答“它是干什么的”和“谁读它”。审计中删掉了两样东西（`docs/architecture.html` 及其生成器）；其余每个文件都有调用方。生成文件单独列出，因为它们绝不能提交。

## 顶层

| 文件 | 是什么 | 谁使用 |
|---|---|---|
| `deploy-inputs.yaml` | 第 1–2 阶段：基础设施和网关基线。操作者唯一需要编辑的文件。 | `preflight.py`（读取）、`fill-inputs.sh`（写入 4 个值）、`inputs-table.py`（渲染表格） |
| `models.yaml` | 第 3 阶段：模型列表和 fallback 策略。 | `preflight.py --with-models`、`models-diff.py`、`deploy.sh models` |
| `version-presets.yaml` | 已验证的 LiteLLM 版本，以及升级门禁的边界。 | `preflight.py`（`check_version`）、`docs/upgrade-procedure.md` |
| `AGENTS.md` | 自动化 agent 可以做什么、不可以做什么。 | 每个 agent 会话；skill 中引用 |
| `Makefile` | `deploy.sh` 和各 linter 的薄封装。 | 人、CI |
| `README.md` / `README.zh-CN.md` | 入口文档，顶部有架构图。 | 人、GitHub |
| `CHANGELOG.md` | 每个版本为什么改动。 | 人 |
| `CONTRIBUTING.md` | 如何修改仓库而不破坏部署路径。 | 贡献者 |
| `SECURITY.md` | 如何报告漏洞。 | 贡献者 |
| `LICENSE` | Apache-2.0。 | GitHub |
| `.gitignore` | 把 state、tfvars、plan、venv 和运行时目录挡在 git 之外。 | git |
| `.gitattributes` | 强制 LF，避免 Windows 检出破坏 `#!/usr/bin/env bash`。 | git |
| `.editorconfig` | 缩进和文件末尾换行规则。 | 编辑器 |
| `.pre-commit-config.yaml` | 提交前运行 `make lint`。 | 贡献者 |
| `.terraform-version` | 1.17.0，CI 和文档假定的版本。 | tfenv 用户、CI |

## `terraform/`：基础设施

十个模块，全部至少被一个示例使用；这里没有摆设。

| 模块 | 创建什么 | 使用方 |
|---|---|---|
| `modules/maas-network` | VPC、五个子网、安全组、堡垒机出方向规则 | `examples/cce-ha` |
| `modules/cce` | 集群加每个可用区一个节点池，GPSSD2 卷 | `examples/cce-ha` |
| `modules/postgres` | RDS PostgreSQL 主备，KMS 加密 | `examples/cce-ha` |
| `modules/redis` | DCS Redis 主备 | `examples/cce-ha` |
| `modules/elb` | Terraform 管理的 ELB（仅 `elb_mode = standalone`） | `examples/cce-ha` |
| `modules/bastion` | 跳板机、其 EIP（可选）和 bootstrap 脚本 | `examples/cce-ha` |
| `modules/observability` | LTS 日志组、AOM Prometheus 实例、告警规则 | `examples/cce-ha` |
| `modules/vpcep` | ModelArts 私网端点 | `examples/cce-ha` |
| `modules/vpn` | 供本地数据中心调用方使用的 VPN 网关（`vpn_enabled`） | `examples/cce-ha` |
| `modules/naming` | `<project>-maas-<component>` 命名和标签约定 | 以上全部 |

| 示例 | 是什么 | 使用方 |
|---|---|---|
| `examples/cce-ha` | 生产环境整套。文档中的一切都指它。 | `deploy.sh`、`destroy.sh`、CI |
| `examples/vm-single` | 一台带本地 PostgreSQL/Redis 的 ECS，仅用于评估。 | README（实验档位） |
| `examples/*/terraform.tfvars.example` | 生成的 tfvars 的样式；真实文件由 `preflight` 写出。 | 人（阅读）、`preflight`（不读取） |
| `examples/*/versions.tf`、`.terraform.lock.hcl` | 固定 provider 版本。 | `terraform init` |
| `examples/cce-ha/backend.tf.example` | 使用 OBS 时复制的远程 state 配置。 | `docs/deployment.md` |

## `charts/litellm/`：应用

| 文件 | 渲染什么 | 说明 |
|---|---|---|
| `templates/configmap.yaml` | 唯一的 LiteLLM 配置文档：`model_list`、路由、缓存、通用设置 | `store_model_in_db: false`；空模型列表渲染为 `[]` |
| `templates/deployment.yaml` | 网关 Pod、探针、`preStop`、checksum 注解 | 配置变化时滚动更新 |
| `templates/migration-job.yaml` | 作为 pre-install/pre-upgrade hook 的 Prisma 迁移 | 数据表从不手工创建 |
| `templates/service.yaml` | ClusterIP（ingress 模式）或 LoadBalancer（standalone） | |
| `templates/ingress.yaml` | 生成内网 ELB 的 `elb.autocreate` 注解 | 不可变；由 `ingress-apply.sh` 收敛 |
| `templates/pdb.yaml` | PodDisruptionBudget，排空节点时保留 3 副本中的 2 个 | |
| `templates/hpa.yaml` | 可选 HPA，默认关闭（`autoscaling.enabled`） | 默认配置下不渲染 |
| `templates/serviceaccount.yaml`、`_helpers.tpl`、`NOTES.txt` | chart 的常规配套 | |
| `values.yaml` | 所有可调项，原因写在行内 | 由 `render-helm-values.py` 读取 |

## `scripts/`：部署引擎

| 脚本 | 做什么 | 调用方 |
|---|---|---|
| `deploy.sh` | 阶段开关：setup、host-check、preflight、plan、apply-infra、apply-stream、deploy-app、verify、bastion-check、ingress、verify-ui、models、seal、unseal | 人、CI、skill |
| `host-check.sh` | 操作机只读检查（OS/WSL、工具、磁盘、ssh、凭据） | `deploy.sh host-check` |
| `bastion-check-remote.sh` | 堡垒机侧工具 / 软件包检查，可选安装 | `remote-deploy.sh bastion-check --prepare` |
| `windows-deploy.ps1` | Bash 阶段的 Windows/WSL2 启动器；拒绝 `/mnt/c` | Windows agent、`docs/windows.md` |
| `windows-setup.ps1` | Windows 上一次性的 WSL2 安装 / 检查 | Windows 上手流程、`docs/windows.md` |
| `windows-deploy.cmd` | 给无法调用 PowerShell 的 agent 用的 cmd.exe 垫片 | Windows agent |
| `lib.sh` | 共享 shell 辅助函数：仓库根目录、运行时目录、凭据、terraform 输出 | 其他所有 shell 脚本 |
| `preflight.py` | 校验参数，渲染 `terraform.tfvars` 和 Helm values | `deploy.sh`、`models` 阶段 |
| `fill-inputs.sh` | 问四个问题，只写入对应行 | 人（第 1 阶段） |
| `inputs-table.py` | 渲染参数表；`--actionable` 只显示剩余项 | 人、agent |
| `set-input.py` | 设置 `deploy-inputs.yaml` 中的一个值 | `deploy.sh seal` / `unseal` |
| `creds.sh` | AK/SK 生命周期：set、status、load、check、clear | 人、`bootstrap.sh`、`remote-deploy.sh` |
| `apply-staged.sh` | 按顺序 apply（网络 → 数据 → 集群 → 全部） | `deploy.sh apply-infra`、文档 |
| `apply-stream.py` | 把 `terraform apply -json` 渲染为实时进度 | `deploy.sh apply-stream` |
| `resolve-az.py` | 为区域选择真实存在的可用区 | `preflight.py` |
| `resolve-cce-version.py` | 向 CCE SDK 查询哪些版本仍受支持 | `deploy.sh`（plan 之前） |
| `check-cce-versions.py` | 对照厂商公告检查固定版本 | CI、`docs/huaweicloud-regions.md` |
| `render-helm-values.py` | 把渲染出的 values 与运行时的 ELB/Ingress 接线合并 | `deploy.sh`、`remote-deploy.sh` |
| `remote-deploy.sh` | 打包 values + chart + 机密，在堡垒机上运行 Helm | `deploy.sh --remote` |
| `ingress-apply.sh` | 收敛不可变的 Ingress 注解，`--check` 报告漂移 | `deploy.sh ingress` |
| `gateway-apply.sh` | 等待 Gateway 变为 Programmed，读取 ELB 私网 IP，证明 readiness | `deploy.sh gateway` |
| `verify-ui.sh` | 通过堡垒机抓取 `/ui/` 并截图 | `deploy.sh verify-ui` |
| `smoke-test.sh` | readiness、模型列表、一次 completion | `deploy.sh verify`、`remote-deploy.sh` |
| `migrate.sh` | 发布在 hook 之后挂掉时重跑迁移 Job | `docs/troubleshooting.md` |
| `mirror-image.sh` | 拉取上游镜像、推送到 SWR、校验 manifest | 堡垒机、`docs/deployment.md` |
| `push-image.sh` | 网络 / 认证 / 磁盘预检、推送、manifest 检查 | `mirror-image.sh` |
| `preflight-network.sh` | 在拉取 419 MB 之前检查到镜像仓库的 DNS/TCP/TLS | `push-image.sh` |
| `models-diff.py` | 新增 / 删除 / 变更的模型和 fallback；标记改名 | `deploy.sh models --check` |
| `destroy.sh` | 先卸载 release 再销毁；没有 `CONFIRM=yes` 拒绝执行 | 人 |
| `handoff.py` | 面向客户的表单，以及本地产物的 scrub/check | `deploy.sh`、`destroy.sh` |
| `check-docs.py` | 每个文件都有说明、每个链接可解析、README 中英一致 | `make lint` |
| `check-monitoring.py` | 看板 JSON 和告警规则保持有效 | `make lint` |
| `check-permissions.sh` | 列出每个阶段需要的 IAM 操作 | `docs/permissions.md` |
| `install-tools.sh` | 安装缺失的 terraform/helm/kubectl/jq/python3 | 人、第 0 阶段 |
| `bootstrap.sh` | 打印工具版本和凭据状态 | 人、`install-tools.sh` |
| `lint.sh` | shellcheck + terraform fmt/validate + helm lint + 文档 + 监控 | `make lint`、CI |

## `docs/`：文档集

| 文档 | 回答什么问题 |
|---|---|
| `index.md` | 哪个问题看哪篇文档；文件地图 |
| `repository-map.md` | 本页：每个文件及其调用方 |
| `architecture.md` | 组件、故障域、请求链路 |
| `architecture.png` / `.zh-CN.png` / `.drawio` / `.zh-CN.drawio` | 架构图（部署时状态），可在 diagrams.net 编辑；两种语言的源文件 |
| `deployment.md` | 逐步部署，以及每个阶段证明了什么 |
| `windows.md` | Windows/WSL2 wrapper、agent 配置和环境检查 |
| `phase1-inputs.md` | 必须决定的四个值及原因 |
| `prompts.md` | 每个阶段可直接粘贴的提示词 |
| `inputs-guide.md` | `deploy-inputs.yaml` 的逐字段参考 |
| `credentials.md` | 提供 AK/SK 的四种方式，以及如何证明已清除 |
| `security.md` | 机密、网络、TLS、IAM、谁可以调用网关 |
| `permissions.md` | 每个阶段需要的 IAM 角色 |
| `sa-checklist.md` | 阶段 1 之前的规划清单 |
| `operations.md` | 扩缩容、升级、回滚、备份、密钥轮换 |
| `upgrade-procedure.md` | 版本升级在 `ACK_UPGRADE=1` 之前要求做什么 |
| `troubleshooting.md` | 现象 → 原因 → 处理 |
| `deployment-optimizations.md` | 真实部署中的现场记录 |
| `manual-deployment.md` | 不允许用 Terraform 时的控制台步骤 |
| `modelarts-intranet.md` | 通过私网端点调用 ModelArts |
| `huaweicloud-regions.md` | 区域、端点、可用区特例、规格编码 |
| `cost.md` | 资源清单和降本手段 |

## 其余内容

| 路径 | 是什么 | 使用方 |
|---|---|---|
| `monitoring/alerting-rules.yaml` | AOM 告警规则（13 个指标） | `check-monitoring.py`、`docs/operations.md` |
| `monitoring/grafana-dashboard.json` | 本地 Grafana 看板 | `check-monitoring.py`、`monitoring/README.md` |
| `monitoring/README.md` | 如何把 AOM/LTS 接入 Grafana | 人 |
| `tests/mock-llm/` | 双模型 mock 上游，加清单和响应头断言 | 网关验证、`docs/verification-report-2026-11-27.md` |
| `secrets/hw.env.example` | AK/SK 文件样式 | `creds.sh` |
| `secrets/app.env.example` | provider 密钥文件样式 | `deploy-app.sh`（env-file） |
| `secrets/README.md` | 机密放在哪里、四种提供方式 | 人、`docs/credentials.md` |
| `skills/litellm-huaweicloud-deploy/SKILL.md` | 面向 agent 的流程和决策 | agent 会话；软链接到 `~/.hermes/skills` |
| `.github/workflows/ci.yml` | terraform fmt/validate、helm lint、shellcheck、文档、监控 | GitHub Actions |

## 验证方法

```bash
git ls-files | wc -l                       # 170 tracked files
for m in terraform/modules/*/; do ...      # 10/10 modules referenced by an example
helm template t charts/litellm ...         # ConfigMap, Deployment, Ingress, Job, PDB, Service, SA
grep -rl '<script name>' .                 # every script has a caller outside docs/index.md
```

结果：没有任何受跟踪文件无人引用。有三样东西因无人引用而删除：`docs/architecture.html` 和 `scripts/draw-architecture-html.py`（旧图及其生成器，已被 PNG/drawio 组合取代），以及 `scripts/__pycache__`（构建残留，现已忽略）。

## 生成文件：绝不提交

| 路径 | 由谁生成 |
|---|---|
| `~/.litellm-deploy/out/*` | `preflight.py`（tfvars、helm values、plan、preflight.json） |
| `~/.litellm-deploy/state/*` | 分阶段 plan、堡垒机密钥、模型快照、handoff 备份 |
| `terraform/examples/*/terraform.tfvars` | `preflight.py` |
| `terraform/examples/*/terraform.tfstate*` | Terraform（含生成的密码） |
| `terraform/examples/*/.terraform/` | `terraform init` |
| `terraform/examples/*/tfplan` | `terraform plan` |
| `.venv-sdk/` | 可选的本地 SDK venv |
