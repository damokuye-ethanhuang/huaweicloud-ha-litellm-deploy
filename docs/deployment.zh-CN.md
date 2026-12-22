> [English](deployment.md) | **中文**

# 部署

这是生产（CCE）档位的**权威端到端部署流程**，其他文档都以本文为准：

| 位置 | 内容 |
|---|---|
| **本文** | 分阶段的权威流程 |
| [AGENTS.md](../AGENTS.md#the-deployment-loop) | 同一流程的 agent 契约版（agent 可以无人值守执行哪些步骤，英文） |
| [docs/manual-deployment.md](manual-deployment.md) | 不允许使用 Terraform 时的控制台手工步骤 |
| [docs/inputs-guide.md](inputs-guide.md) | `deploy-inputs.yaml` 怎么填 |
| [docs/sa-checklist.md](sa-checklist.md) | 阶段 1 **之前**要完成的规划清单 |
| [README.zh-CN.md](../README.zh-CN.md#快速开始) | 60 秒版本，实验档位 |

## 流程总览

```
setup ──────► install missing tools, then host-check (OS/WSL, disk, ssh, credentials)
        │
        ▼
fill deploy-inputs.yaml
        │
        ▼
[0] preflight ──► validates inputs, renders tfvars / helm values / models
        │           artifacts land in out/<project>/
        ▼
[1] plan ──────► saves tfplan, costs nothing, changes nothing
        │
        ▼
   OPERATOR REVIEWS THE PLAN          ◄── the only mandatory stop
        │
        ▼
[2] apply-infra ─► VPC, subnets, SG, CCE, RDS, DCS, ELB, LTS/AOM, bastion
        │           20–40 min, dominated by CCE
        │           RDS is created EMPTY: databases exist, tables do not
        ▼
[2b] bastion-check ► kubectl/helm/curl/tar/jq on the bastion; --prepare installs
        ▼
[3] deploy-app ──► kubeconfig, Secret, SQL schema migration, helm upgrade
        │           migration Job runs FIRST, then pods start
        │           run from the bastion: CCE has no public endpoint
        ▼
[4] verify ──────► readiness, /v1/models, one real completion, tables present
        │
        ▼
   hand out a tenant key (never the master key)
```

单一入口：

```bash
./scripts/deploy.sh <stage>              # preflight | plan | apply-infra | apply-stream | deploy-app | verify | all
./scripts/deploy.sh --remote <stage>     # run an in-cluster stage on the bastion
```

### 每个阶段在哪台机器上执行

VPC 外的机器可以创建基础设施（云 API 是公开的），但**访问不到集群和网关**：CCE API 没有公网端点，ELB 是内网的。只有 VPC 内的那台主机叫堡垒机；云外的 Ubuntu 主机是操作机。

| 阶段 | 主机 | 原因 |
|---|---|---|
| setup | 操作机（云外 Ubuntu） | 安装缺失工具，然后运行 `host-check` |
| host-check | 操作机（云外 Ubuntu） | 在任何云调用之前检查 OS/WSL、工具链、磁盘和凭据 |
| preflight | 操作机 | 渲染产物，不调用云接口 |
| plan, apply-infra | 操作机 | 只用云 API |
| bastion-check | **堡垒机**（由操作机驱动） | 检查 kubectl/helm/软件包；`--prepare` 下载并安装缺失工具 |
| deploy-app | **堡垒机** | 需要集群 API 和 helm |
| verify | **堡垒机** | ELB 私网 IP 只在 VPC 内可路由 |
| 日常运维 kubectl / helm / psql | **堡垒机** | 原因同上，另外只有 ops 子网能访问数据层 |

`--remote` 自动完成交接：把渲染出的 values 和 chart 打包上传到 `/root/litellm-bundle`，并在那里执行 helm。Secret 内容、SWR 拉取凭据和 kubeconfig **不会**上传：每条远程命令通过自己的 SSH 会话把它们流式写入一个私有 tmpfs 目录，命令结束即删除，堡垒机上不留任何机密。`./scripts/remote-deploy.sh cleanup` 删除 bundle 本身。堡垒机只需要 kubectl、helm、curl、tar 和 jq，不需要 Terraform、云凭据或仓库副本。`bastion-check --prepare` 在 `deploy-app` 之前预先下载安装缺失工具；它不需要 kubeconfig（kubeconfig 随 bundle 到达）。不要把操作机上的二进制文件拷到堡垒机，见 [`docs/deployment-optimizations.md`](deployment-optimizations.md) 第 6、8 节。

每个阶段都是幂等的，可以重复执行。`all` 虽然存在，但绝不能无人值守运行，因为它包含 `apply`。

## 0. 一次性准备

### 工具链

| 工具 | 版本 | 用途 |
|---|---|---|
| Terraform | >= 1.17（固定在 `.terraform-version`；可复用模块接受 >= 1.6） | 基础设施；更旧版本在 `scripts/apply-staged.sh` 使用的 `-target` apply 下会 panic |
| Helm | >= 3.14 | chart |
| kubectl | >= 1.28 | 访问集群 |
| Python 3 | >= 3.9 | preflight、SDK、各类检查 |
| jq, curl | 任意较新版本 | 脚本 |
| Docker | 可选 | 把镜像同步到 SWR |

新机器上，`./scripts/deploy.sh setup` 会安装缺失工具（安装前会提示；`DRY_RUN=1` 只预览），然后运行 `./scripts/deploy.sh host-check`。`host-check` 是只读门禁：它额外检查 WSL/`/mnt/c`、运行时目录、磁盘和 ssh，并指向 [`docs/deployment-optimizations.md`](deployment-optimizations.md) 中的环境经验：第 6 节（云上的工具）、第 8 节（堡垒机出网）、第 9 节（密钥认证）、第 10 节（网络预检）。详细的版本报告仍由 `./scripts/bootstrap.sh` 提供。

入口脚本是 Bash，原生 PowerShell/cmd 不能直接运行。Windows 上先运行一次 `scripts/windows-setup.ps1 -Install`（安装或修复 WSL2），在 WSL 文件系统内 clone 仓库，然后用 `scripts/windows-deploy.ps1` 或直接在 WSL 内执行。见 [`windows.zh-CN.md`](windows.zh-CN.md)。堡垒机是另一台独立的 Linux 主机：本仓库通过 ssh 驱动它，绝不在上面安装仓库。

### 凭据

创建一个**专用 IAM 用户**，不要复用生产账号的 AK/SK。凭据放在一个文件里：`$LITELLM_DEPLOY_HOME/secrets/hw.env`（已 gitignore）：

```bash
./scripts/creds.sh set        # prompts, hides input, chmod 600
./scripts/creds.sh status     # masked view of what preflight will use
./scripts/creds.sh clear      # back to empty, run this after testing
```

提供密钥有四种方式（交互式 `set`、环境变量、`set --from-env`、SDK profile）。这四种方式、该命令会给出的四种报错，以及测试后如何证明密钥已清除，见 [`credentials.zh-CN.md`](credentials.zh-CN.md)。

如果凭据由客户提供，把 `./scripts/handoff.py form` 的输出发给对方：它写明了每个值填到哪里，不会要求在聊天窗口里发送密钥。shell 中导出的 `HW_ACCESS_KEY` / `HW_SECRET_KEY` 优先级仍高于该文件，所以 CI 不需要在磁盘上放文件。

华为云 Terraform provider 和 Python SDK 使用同一条凭据链，所以 `~/.huaweicloud/credentials` 也可以用。本仓库不包含任何签名代码。

最小服务权限范围（生产环境应进一步收窄）：

```
vpc:* nat:* elb:* ecs:* evs:* ims:* cce:* rds:* dcs:* kms:* csms:*
lts:* aom:* smn:* ces:* vpn:* vpcep:* swr:*
```

### CCE 版本

CCE 会下线旧的 Kubernetes 版本，各区域接受的版本也随时间变化，所以 `deploy-inputs.yaml` 有意把 `cce_cluster_version` 留空，由 `deploy.sh` 在每次运行时解析。

**没有任何 API 能列出受支持的集群版本**，动手找之前值得先知道这一点。`ShowVersion` 返回的是 API 元数据（字符串 `v3`），`ShowClusterSupportConfiguration` 返回 `kube-apiserver` 调优之类的组件开关，`ListReleases` 并非所有区域都发布（cn-southwest-2 返回 404）。因此解析使用两个真实来源：

1. CCE 官方版本策略公告，解析其中的商用 / 公测 / EOS 生命周期表；
2. 实时探测：发起一个使用故意伪造的 VPC ID 的建集群请求。如果 API 报的是 VPC 错误而不是版本错误，说明该区域接受这个版本。

```bash
python3 -m venv .venv-sdk
.venv-sdk/bin/pip install huaweicloudsdkcce
.venv-sdk/bin/python scripts/resolve-cce-version.py --dry-run      # show
.venv-sdk/bin/python scripts/resolve-cce-version.py --probe v1.34  # test one
./scripts/check-cce-versions.py                                    # preset drift
```

公告 URL 写在 `scripts/resolve-cce-version.py`（`BULLETIN`）里；华为如果移动了页面，在那里更新。页面不可达时，脚本回退到一个已知可用的下限版本并明确告知。应把它当作需要人工查看页面的信号，而不是成功。

如果必须固定版本，写进 `deploy-inputs.yaml` 并注明原因。

### 可用区

`az_policy: auto`（默认）向区域查询哪些可用区在线、哪些提供所需节点规格，再按 `az_preferred` 从中选择。解析结果写回 `az_list`，只有这个列表会传给 Terraform。`huaweicloud_availability_zones` 没有过滤参数，偏好无法用 HCL 表达，也不应在 HCL 里伪造。

```bash
.venv-sdk/bin/python scripts/resolve-az.py --dry-run
```

设置 `az_policy: fixed` 可以严格按填写值固定可用区并跳过查询。cn-southwest-2 当前在线的可用区是 `2a/2d/2e/2f`（没有 `2b`/`2c`）；默认偏好是 `2d/2e/2f`，因为 `2a` 是较老的可用区。

### 权限

[`docs/permissions.zh-CN.md`](permissions.zh-CN.md) 列出了每个服务需要的 IAM 角色以及哪个阶段用到。首次 apply 前先检查身份权限：

```bash
./scripts/check-permissions.sh          # read-only probe, prints a matrix
```

否则 `403` 会在 `apply` 中途才暴露，此时部分资源已经创建。

### 远程 state（推荐）

state 中包含生成的密码和集群 kubeconfig。

```bash
cp terraform/examples/cce-ha/backend.tf.example terraform/examples/cce-ha/backend.tf
# edit bucket / key / region, enable server-side encryption on the bucket
terraform -chdir=terraform/examples/cce-ha init -migrate-state
```

桶的访问权限只给部署角色和一个小的运维组。state 要当机密对待，而不是配置。

## 1. 填写参数

`deploy-inputs.yaml` 是你**唯一**需要编辑的文件。所有资源名都由 `project_name` 派生，改一个值就能给整套资源改名。

```bash
python3 scripts/inputs-table.py            # Markdown table of every field
python3 scripts/inputs-table.py --format csv
```

最容易填错的五个字段：

| 字段 | 实际控制什么 |
|---|---|
| `project_name` | 所有资源名的前缀（`<project>-maas-vpc` 等） |
| `client_cidrs` | 谁可以调用 `/v1/*`。必须是**私网**段；ELB 是内网的，永远看不到公网源地址 |
| `admin_cidrs` | 谁可以访问 Admin UI 和密钥管理 API。应比 `client_cidrs` 窄，通常是堡垒机所在子网 |
| `bastion_ssh_cidrs` | 谁可以 SSH 到堡垒机。你的**办公 / 公网出口**网段填在这里 |
| `certificate_id` | ELB 证书的 **UUID**，不是显示名称（仅当 `enable_https = true`） |

在 `client_cidrs` 或 `admin_cidrs` 中填公网段会被有意拒绝：内网负载均衡收不到来自互联网的流量，这样的规则只会带来虚假的安全感。

## 2. 阶段：preflight

```bash
./scripts/deploy.sh preflight
```

离线检查所有参数，按 `version-presets.yaml` 校验版本，然后渲染：

```
out/<project>/
├── terraform.tfvars        # for the CCE tier
├── helm-values.yaml        # ELB annotations, resources, models
├── models.yaml             # model_list + fallbacks
├── query-plan.json         # resource naming plan
└── preflight.json          # machine-readable result
```

继续之前修掉所有 `FAIL`。`python3 scripts/preflight.py --json` 以 JSON 输出同样的结果，agent 应读取这一份。

常见阻塞项及含义见 [AGENTS.md](../AGENTS.md#what-each-check-means)。

## 3. 阶段：plan

```bash
./scripts/deploy.sh plan
```

生成 `terraform/examples/cce-ha/tfplan`。阅读 plan：

```bash
terraform -chdir=terraform/examples/cce-ha show -no-color tfplan | less
```

重点看有状态资源上的 `-/+`（替换）和 `-`（删除）：`huaweicloud_rds_instance` 或 `huaweicloud_cce_cluster` 被替换意味着重建，不是更新。如果替换不在预期内，停下来修正参数，不要 apply。

> **这是强制的人工停顿点。** 在有人读完 plan 之前，不得运行 `apply-infra`。

## 4. 阶段：apply-infra

```bash
./scripts/deploy.sh apply-infra
```

耗时 20–40 分钟，主要是 CCE 节点创建。部分失败后可以安全地重新执行。

### 不用轮询也能看进度

`apply-infra` 只在资源开始和结束时各打印一行，所以创建 CCE 集群或 RDS 实例时会有很多分钟没有任何输出。Terraform 本身会输出稳定的事件流（`-json`，UI 1.0，约每 10 秒一次 `apply_progress`）；`apply-stream` 负责渲染它，并保留同样的 plan 门禁：

```bash
./scripts/deploy.sh plan
./scripts/deploy.sh apply-stream     # applies the same saved plan, with progress
```

```
12:03:02 apply tfplan
12:03:02 plan: 31 create
12:03:03 + create  huaweicloud_cce_cluster.this
12:03:13 · huaweicloud_cce_cluster.this Still creating... [10s elapsed]
12:18:44 ✓ huaweicloud_cce_cluster.this 15m41s id=...
12:19:02 apply complete 31 added, 0 changed, 0 destroyed in 16m00s
```

- 每个事件都归档到 `$LITELLM_DEPLOY_HOME/out/apply-timeline.jsonl`；运行结束时列出最慢的 5 个资源，之后可以直接分析慢在哪里，不必重跑；
- `--heartbeat`（30 秒）在 provider 长时间无输出时重新打印进行中的资源，用来区分“慢”和“卡死”；
- `--replay $LITELLM_DEPLOY_HOME/out/apply-timeline.jsonl` 回放某次历史运行，便于附到工单；
- 输出值只计数，从不打印。

这些功能有意保留在 CLI 里。Terrakube、Atlantis、tf-controller 都是好项目，但各自要引入一个服务端、自己的 state/workspace 模型和 Git 工作流；本仓库已经通过 Terraform 加堡垒机获得了这些能力，而且约束条件是一个没有公网端点可挂载服务的私有网络。

### 创建顺序（使用分阶段脚本）

`apply-infra` 执行一次扁平的 `terraform apply`，无法控制 Terraform 选择的顺序。首次部署，以及任何已经失败过的情况，改用分阶段脚本：

```bash
./scripts/apply-staged.sh              # all five stages, in order
./scripts/apply-staged.sh edge data    # only the named ones, in given order
DRY_RUN=1 ./scripts/apply-staged.sh    # plan only
```

| 阶段 | 创建内容 | 为什么放在这里 |
|---|---|---|
| 1 `edge` | ELB + 访问日志。**`elb_mode = ingress` 时跳过**（ELB 由 Ingress 控制器在 `deploy-app` 之后创建） | 最快（约 10 秒），历史上也是接线风险最高的部分；问题在一分钟内暴露，而不是等数据库建完之后。 |
| 2 `data` | RDS 主备 + `litellm` 数据库 | 前置耗时最长（约 5 分钟）；没有它下游都无法测试。 |
| 3 `compute` | 3 个 CCE 工作节点，每个可用区一个 | 慢且复杂（约 10–15 分钟），但只依赖网络和集群。 |
| 4 `cache` | DCS Redis 主备 | 原地更新，很快。 |
| 5 `ops` | 堡垒机 + EIP 绑定 | 按量计费且完全独立。放在最后，前面阶段失败时不会留下计费中的公网 IP。 |

阶段按依赖关系划分，而不是按代码块：每个阶段只引用前面阶段已经创建的资源。每个阶段把 plan 保存到 `.local/plans/<stage>.tfplan`，并 apply 这一份 plan。

> `-target` 要求 Terraform **≥ 1.17**；旧版本在 `-target` 下做变量校验时会 panic（见 [`docs/troubleshooting.zh-CN.md`](troubleshooting.zh-CN.md)）。


值得了解的输出：

| 输出 | 含义 |
|---|---|
| `gateway_private_ip` | 内网 ELB 私网 IP。**`elb_mode = ingress` 时为空/null**，请从 Ingress 读取 |
| `gateway_url` | `http(s)://<elb-private-ip>`，调用方使用的端点；ingress 模式下为空 |
| `elb_mode` | `ingress`（默认）、`standalone` 或 `gateway`（ELB 归 Envoy Gateway 插件所有；响应头 Lua 过滤器需要此模式） |
| `ingress_elb` | chart 渲染的 `elb.autocreate` 参数：前端子网（**access**，即 CCE 前端子网）、后端子网（**app**）、可用区、L7 规格 |
| `client_acl_id` | ELB 监听器白名单背后的 VPC IP 地址组（`client_cidrs` + `admin_cidrs` + ops 子网） |
| `bastion.public_ip` / `bastion.ssh` | 整套环境中**唯一**的公网 IP，以及一条可直接使用的 SSH 命令 |
| `cluster_id`, `kube_config_raw` | 集群访问（敏感） |
| `database`, `redis` | 连接信息（敏感） |
| `app_env` | Secret 的内容（敏感） |
| `observability` | LTS 日志组、ELB 和应用日志流、ELB 访问日志是否已绑定、AOM 端点 |
| `encryption` | 当前生效的分支（`kms` / `dew` / `disabled`） |

`terraform output` 会明文打印机密，终端回滚记录要按敏感信息处理。

## 5. 阶段：deploy-app

CCE **没有公网端点**，所以本阶段应在堡垒机上执行。两种方式：

```bash
# A. automated handoff (recommended)
export BASTION_KEY=~/.ssh/litellm-bastion
./scripts/deploy.sh --remote deploy-app

# B. step by step (secrets still streamed per command, never stored)
./scripts/remote-deploy.sh push
./scripts/remote-deploy.sh exec "bash /root/litellm-bundle/install.sh"
./scripts/remote-deploy.sh cleanup      # optional: remove the bundle afterwards
```

`--remote` 运行 `scripts/remote-deploy.sh`：`bundle` → `push` → 在堡垒机上执行 helm。如果 push 失败，检查 `$LITELLM_DEPLOY_HOME/out/bastion/` 下的 bundle。

**某个版本第一次 `deploy-app` 之前**（在堡垒机上执行）：

```bash
./scripts/mirror-image.sh <version>     # upstream -> SWR; once per version
```

当镜像引用不是 SWR 路径时，`deploy-app` 会立即失败，错误信息里带有这条命令。

它按顺序做这些事：

1. 把 `kube_config_raw` 写入 `~/.kube/litellm-cce.yaml`（0600）；
2. 创建命名空间和 `litellm-secrets` Secret，内容来自 Terraform 输出，并合并 `$LITELLM_DEPLOY_HOME/secrets/app.env`（已 gitignore）中的 provider 密钥；
3. 渲染 values 文件（`scripts/render-helm-values.py`）。`elb_mode = ingress` 时写入 `kubernetes.io/elb.autocreate`（独享型，`type: inner`，ELB 私网 IP 在 **access** 子网，后端在 **app** 子网），Service 保持 `ClusterIP`；`standalone` 时改为写入 ELB ID、class、协议端口和证书注解；
4. 执行 `helm upgrade --install --wait`。Helm 先执行 **SQL 迁移 Job**（`pre-install` / `pre-upgrade` hook，权重 -5）并等待完成，之后才替换 Deployment，见 [5.1](#51-数据表由-litellm-自带迁移创建而不是本仓库的-sql)；
5. 运行冒烟测试。

迁移失败时发布会停止，旧 Pod 继续提供服务。修复原因后重新执行；见 [troubleshooting](troubleshooting.zh-CN.md)。

Provider 密钥放在 `$LITELLM_DEPLOY_HOME/secrets/app.env`（绝不写进 `deploy-inputs.yaml`，绝不出现在命令行上）。某个模型的 `api_key_env` 在该文件中不存在时，该模型就是没有密钥，对不做认证的端点来说这是合法的。

### 网关的私网 IP 在哪里？

`elb_mode = ingress` 时没有对应的 `terraform output`：ELB 是在 Ingress 控制器协调时才创建的，晚于 plan 好几分钟。要问集群，而不是查 state：

```bash
kubectl -n litellm get ingress \
  -o jsonpath='{.items[0].status.loadBalancer.ingress[0].ip}{"\n"}'
```

`./scripts/deploy.sh --remote verify` 做的正是这件事：最多轮询 5 分钟，再回退到 API server。该地址总是属于 **access** 子网（CCE 前端子网）；ELB 的后端是 **app** 子网上的节点端口。如果 `kubectl` 显示 Ingress 没有 `ADDRESS`，说明控制器还没处理完，见 [troubleshooting](troubleshooting.zh-CN.md)。

### 5.1 数据表由 LiteLLM 自带迁移创建，而不是本仓库的 SQL

本仓库有意不提供 `CREATE TABLE` 步骤和 schema 文件。schema 属于 LiteLLM，因此由镜像内置、自动运行的 Prisma 迁移来应用：

| 时机 | 谁创建什么 |
|---|---|
| `apply-infra` | RDS PostgreSQL 16 主备，以及带角色和密码的**空逻辑库**。没有表，没有 DDL。 |
| `deploy-app` → `helm upgrade` | Helm 先运行迁移 Job（`pre-install`/`pre-upgrade`，权重 `-5`）并等待完成。该 Job 是 `litellm --skip_server_startup`，带 `DISABLE_SCHEMA_UPDATE=false`，由 `prisma migrate deploy` 创建 LiteLLM 需要的全部表、索引和枚举。 |
| `deploy-app` → Pod | 只有 Job 成功**之后**才启动，且带 `DISABLE_SCHEMA_UPDATE=true`，因此 Pod 从不做迁移，两个 Pod 之间也不会竞争。 |

重复运行 `deploy-app` 是安全幂等的：Prisma 只应用尚未应用过的迁移，第二次运行什么都不做。

Job 定义在 `charts/litellm/templates/migration-job.yaml`，成功后删除（`hook-succeeded`）。

**不要向这个数据库手写 SQL 或导入 dump。** LiteLLM 启动时检查迁移状态；由第三方 dump 建出的 schema 要么被拒绝，要么悄悄偏离，下一次真正的升级会失败。需要种子数据时用 Admin UI 或 API，不要用 `psql INSERT`。

在堡垒机上验证：

```bash
# did the migration run and succeed?
kubectl -n litellm get jobs -l app.kubernetes.io/component=migration
kubectl -n litellm logs job/$(kubectl -n litellm get jobs \
  -l app.kubernetes.io/component=migration -o jsonpath='{.items[0].metadata.name}') --tail=40

# do the tables exist? (read-only check from the ops subnet)
psql "$LITELLM_DATABASE_URL" -c '\dt'
# LiteLLM_ProxyModelTable, LiteLLM_VerificationToken, LiteLLM_TeamTable,
# LiteLLM_SpendLogs, LiteLLM_UserTable, ... plus the _prisma_migrations table
```

`_prisma_migrations` 是权威记录：每个已应用的迁移一行。如果网关在服务流量而这张表是空的，说明有东西绕过了 Job。

发布失败且 Job 已被回收时的应急手段：

```bash
./scripts/migrate.sh     # re-applies the chart's migration Job and waits for it
```

已存储的 provider 凭据靠 `LITELLM_SALT_KEY` 才能解读，因此从备份恢复的数据库必须搭配同一备份时点的 salt。

## 5.2 第 3 阶段：模型（与基础设施分开）

`deploy-app` 结束时 `model_list` 是空的，这正是目的：在任何 provider 存在之前，先证明网关、数据库、Redis、认证和 UI 正常。`/v1/models` 返回 200 和 `[]` 是第 2 阶段的退出标准。

模型和 fallback 由单独的阶段从 `models.yaml` 应用：

```bash
./scripts/deploy.sh models --check    # validate + diff against the applied snapshot
./scripts/deploy.sh models --apply    # render, helm upgrade, snapshot
./scripts/deploy.sh models --rollback # re-apply models.prev.yaml
```

`--check` 不访问任何系统，维护窗口前在操作机上运行是安全的。`--apply` 需要访问集群：本地带 kubeconfig 执行，或用 `--remote models --apply` 通过堡垒机执行。

有两个设置保证该文件是唯一权威来源。`store_model_in_db: false`（chart）和 `STORE_MODEL_IN_DB=False`（环境变量）都是有意为之：任一为 true 时，在 Admin UI 添加的模型会写进数据库，两份列表会在没有任何报错的情况下出现分歧。UI 仍可用于管理密钥和查看用量，但不是模型来源。

配置变更会滚动更新 Pod；`maxUnavailable: 0` 和 `preStop` 保证进行中的流式请求不中断，因此在 3 副本下改模型不会造成请求失败。

## 6. 阶段：verify

```bash
./scripts/deploy.sh --remote verify        # runs on the bastion
MODEL=glm-5.3 ./scripts/deploy.sh --remote verify   # also sends one real completion

kubectl -n litellm get pods                # 3/3 Running, across AZs
```

在 VPC 内手工检查：

```bash
curl -s http://<elb-private-ip>/health/liveliness
curl -s http://<elb-private-ip>/health/readiness      # db: connected, redis: connected
curl -s http://<elb-private-ip>/v1/models -H "Authorization: Bearer ***" | jq -r '.data[].id'
```

数据库检查：即使 schema 有问题，网关也可能从内存返回 `/v1/models`，所以要直接确认表：

```bash
# on the bastion
kubectl -n litellm get jobs -l app.kubernetes.io/component=migration
psql "$LITELLM_DATABASE_URL" -c "select count(*) from _prisma_migrations where finished_at is not null;"
```

计数非零且没有 `rolled_back_at` 的行，说明 schema 与镜像一致。如果 Job 已被删除（hook-succeeded），这是仅存的记录，所以要在这里检查而不是想当然。

然后验证冒烟测试覆盖不到的一点：**让主模型失败**，确认请求在 fallback 上成功。这是双模型布局的全部意义，也是大家最常跳过的一项检查。

Admin UI 位于 `http://<elb-private-ip>/ui`。不要把主密钥交给调用方，应签发租户 Key（[security](security.zh-CN.md#谁可以调用网关)）。

## 7. 部署之后

- 导入告警规则和看板：[monitoring/README.md](../monitoring/README.md)
- 在 CMDB 中记录 `owner`、区域、可用区和解析出的 CCE 版本
- 备份 `LITELLM_SALT_KEY` 和 Terraform state；丢失 salt 会导致所有已存储的 provider 凭据无法读取
- 预算 / 成本复核：[cost.zh-CN.md](cost.zh-CN.md)

## 8. 镜像供应链：堡垒机 → SWR → Pod

这是**设计本身**，不是优化项。节点没有公网出口（只有 `model_endpoint_mode = nat` 时才创建 NAT 网关），因此引用任何公网镜像仓库的 Pod 都会停在 `ImagePullBackOff`，且没有可读的错误。镜像进入集群只有一条路径：

    upstream mirror --(bastion, 300 Mbit/s traffic-billed EIP)--> SWR --(intranet)--> pods

deploy-inputs 中的键（`image_supply` 段）：

| 键 | 默认值 | 含义 |
|---|---|---|
| `image_supply_chain` | `swr` | `swr` = 上面这条路径；只有节点本来就能访问某个镜像仓库时才用 `direct` |
| `swr_org` | – | SWR 组织；`terraform output litellm_image` 解析为 `swr.<region>.myhuaweicloud.com/<swr_org>/litellm:<version>` |

在**堡垒机**（唯一的公网主机）上执行，每个版本一次：

```bash
./scripts/mirror-image.sh 1.106.3
```

它从实测最快的上游（`ghcr.nju.edu.cn`，在 cn-southwest-2 约 7 MB/s）拉取，推送到 SWR，并在目标端校验 manifest。内部调用 `push-image.sh`，后者先运行 `preflight-network.sh`（DNS、TCP 443、仓库握手、**认证**、磁盘）。不要直接写 `docker push ... | tail`：管道返回的是 `tail` 的退出码，推送被拒绝看起来也像成功。

已验证的上游镜像源（2026-10，cn-southwest-2）：

| 来源 | 实测速度 | 说明 |
|---|---|---|
| `ghcr.nju.edu.cn` | 7.0 MB/s | 堡垒机从这里拉取 |
| `ghcr.io` 直连 | 挂起 | 节点不可达 |
| 同区域 SWR | 内网 `100.125.x` | Pod 唯一正确的来源 |

**SWR 认证**：`docker login -u {region}@{AK} -p {SK}` 会被**拒绝**，报 `denied: Authenticate Error`。要改用临时登录凭据：

```bash
# POST (GET returns 404), X-Auth-Token = IAM token for the project
POST https://swr-api.<region>.myhuaweicloud.com/v2/manage/utils/secret
# -> auths[host].auth = base64(user:pass)
```

该凭据有效期 **24 h**。两条部署路径都会在每次 `deploy-app` 时自动刷新 `swr-cred` 拉取密钥（通过 `mirror-image.sh --print-creds`），因此密钥过期会表现为本地快速失败，而不是两天后的 `ImagePullBackOff`。手工命令仅供参考：

```bash
kubectl -n litellm create secret docker-registry swr-cred \
  --docker-server=swr.<region>.myhuaweicloud.com \
  --docker-username=<user> --docker-password=<pass>
```

当 `image_supply_chain = swr` 而镜像仍指向公网仓库时，`deploy-app` 拒绝安装，错误信息中给出镜像同步命令。

镜像仓库端点和管理端点不同，不能混用：`swr.<region>`（镜像仓库，`/v2/` -> 401）和 `swr-api.<region>`（管理）。

## 8.1 节点规格（实测，不是估算）

LiteLLM 官方建议是**每个 Pod 1 vCPU / 4 GiB，requests == limits**（docs.litellm.ai/docs/proxy/prod）。节点除了满足这个值，还要容纳 CCE 系统 Pod（内存约 0.9 GiB；在 4 vCPU 节点上 requests 最多约 3.25 vCPU）：

| 规格 | 可分配 | 结论 |
|---|---|---|
| `ac8.xlarge.4`（4C16G） | 3920m CPU | **不可用**：系统 Pod 占 3250m，只剩 670m，1 vCPU 的 Pod 永远调度不上；副本会挤到同一个可用区 |
| `ac8.2xlarge.2`（8C16G） | 7910m CPU | **可用**：每个可用区一个副本，并留有滚动更新的余量 |

`cce_node_flavor` 不能原地修改：provider 会报 `flavor_id can't be updated`。Terraform 必须销毁并重建节点（对节点资源做 target，apply，再 apply 一次）。

检查结果：`kubectl get pods -o wide` 应显示副本分布在三个不同 `topology.kubernetes.io/zone` 值的节点上。chart 的可用区打散有意设为 `DoNotSchedule`。如果用 `ScheduleAnyway`，调度器会把所有副本塞进一个可用区，单可用区故障就会让网关整体不可用。

## 8b. 收敛 Ingress，并证明 UI 能渲染

`deploy-app` 只在首次创建 Ingress；之后 `kubernetes.io/elb.autocreate` 注解无法修改（API 会拒绝，旧 ELB 继续服务）。需要改子网、可用区列表、端口或规格时：

```bash
./scripts/ingress-apply.sh --check    # report drift, change nothing (exit 2 = drift)
./scripts/deploy.sh ingress           # delete + recreate, then prove readiness
CONFIRM=yes ./scripts/deploy.sh elb-logs   # re-bind the access log to the new ELB
```

该阶段不靠猜测：它从渲染出的 bundle（helm 使用的同一份文件）读取期望注解，因此“Terraform 说的”和“集群里实际的”不会悄悄分歧。动手之前它先打印解析出的可用区列表和子网 ID，因为 ID 类型填错这种故障只会在 `kubectl describe ingress` 里以 `ELB.8904` 出现。

当 chart 走 Gateway API 路径（`gateway.enabled=true`，CCE Envoy Gateway 插件）时，没有需要收敛的不可变注解。用 `elb_mode = gateway` 选择该路径；渲染器设置 `gateway.enabled`、监听端口和响应头策略，Terraform 不创建 ELB。同一次 apply 通过 `huaweicloud_cce_addon` 安装 Envoy Gateway 插件（条件是 `elb_mode = gateway`，版本为 `envoy_gateway_version`），不需要在控制台点击。chart 把 Gateway 命名为 `<release>-gateway`，避免插件的数据面 Service/Deployment 与 LiteLLM 工作负载重名，并渲染一个 `EnvoyProxy`，带内网 ELB 注解和插件的 hwofficial Envoy 镜像（`gateway_envoy_image`），因为上游默认值是节点拉不到的 `docker.io/envoyproxy/envoy`。监听器默认是 HTTP 80；当 `gateway_tls_csms_secret_name` 指向一个 CSMS 证书时为 HTTPS 443，此时 Gateway 用 `kubernetes.io/tls` Secret 终结 TLS，而不是用 ELB 的 `certificate_id`。监听器访问控制注解对插件创建的 ELB 不生效。

对应的阶段等待 Gateway 变为 `Programmed`，并从其状态读取 ELB 私网 IP：

```bash
./scripts/gateway-apply.sh --check    # report drift, change nothing (exit 2 = drift)
./scripts/deploy.sh gateway           # wait, then prove readiness through the ELB private IP
```

`verify`、`verify-ui` 和远程 bundle 都先从 Gateway 解析 ELB 私网 IP，再回退到 Ingress，因此两种入口都不需要改上述命令。

需要可视化证据时，在 VPC 外的机器上执行：

```bash
./scripts/deploy.sh verify-ui         # writes $LITELLM_DEPLOY_HOME/out/verification/litellm-ui.{html,png}
```

它通过堡垒机抓取 `/ui/`，打开一条到私网 IP 的 ssh 隧道，用无头 Chrome 渲染页面，然后调用 readiness 和 `/v1/models`。产物已 gitignore；把它们附到变更单上，代替对部署结果的文字描述。

## 8c. 收尾：封闭整套环境（不留公网 IP）

这套设计最终是封闭的。只有堡垒机持有过公网 EIP，所以最后一步只是一个开关：

```bash
./scripts/deploy.sh seal                 # renders + plans, changes nothing
CONFIRM=yes ./scripts/deploy.sh seal     # applies: EIP + association destroyed
```

`seal` 把 `bastion_eip_enabled: false` 写进 `deploy-inputs.yaml`，而不是传 `-var`，因为 `-var` 覆盖会让文件里仍然是 `true`，下一次普通 `apply` 又会把 EIP 建回来。apply 之后它会断言结果：`bastion_public_ip` 为空，state 中不再有 `huaweicloud_vpc_eip`。

之后按设计失效的操作：

| 操作 | seal 之后 |
|---|---|
| 从互联网 ssh 到堡垒机 | 超时（EIP 已不存在） |
| `./scripts/deploy.sh --remote ...` | 访问不到堡垒机；先执行 `unseal` |
| 从 VPC 外调用网关 | 本来就不行，ELB 是内网的 |
| Pod 从 SWR 拉镜像、向 LTS/AOM 写数据 | 不受影响（全部在 VPC 内或云内网） |

`CONFIRM=yes ./scripts/deploy.sh unseal` 重新创建 EIP 用于维护。公网地址会变化，凡是固定了旧地址的白名单都要更新。

## 9. 销毁

```bash
CONFIRM=yes ./scripts/destroy.sh terraform/examples/cce-ha
./scripts/handoff.py scrub     # back up, then clear AK/SK and customer values
./scripts/handoff.py check     # must print "clean"
```

销毁整套环境会删除数据库。数据重要的话，先做一次手工备份。

`scrub` 在清除之前把 `deploy-inputs.yaml` 和 `secrets/` 下的内容复制到 `$LITELLM_DEPLOY_HOME/state/handoff-<timestamp>/`（已 gitignore）：项目名、客户网段、模型端点和两个凭据文件。交还笔记本或提交 PR 之前运行 `check`。

## 阶段检查清单

每完成一个阶段就勾选，不要留到最后：

- [ ] `docs/sa-checklist.md` 全部勾选
- [ ] 专用 IAM 用户、最小权限策略、控制台账号启用 MFA
- [ ] 远程 state 放在加密的私有 OBS 桶
- [ ] `cce_cluster_version` 已解析（或带原因固定）
- [ ] preflight：零 `FAIL`
- [ ] plan：已由人阅读，每一处替换都有解释
- [ ] apply-infra：输出已记录到可持久保存的地方
- [ ] apply-infra：RDS 为主备，逻辑库存在但是**空的**（还没有表，这是正确的）
- [ ] deploy-app：迁移 Job 在 Pod 滚动更新前成功
- [ ] deploy-app：Pod 以 `DISABLE_SCHEMA_UPDATE=true` 启动（没有 Pod 做迁移）
- [ ] verify：`_prisma_migrations` 有数据行且没有回滚记录
- [ ] verify：readiness 正常，`/v1/models` 列出两个模型
- [ ] verify：强制主模型失败，证明 fallback 生效
- [ ] 告警规则和看板已导入
- [ ] 已签发租户 Key，主密钥仅运维保留
