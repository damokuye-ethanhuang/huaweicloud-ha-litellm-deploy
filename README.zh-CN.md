# 华为云 LiteLLM 高可用网关

用 Terraform + Helm 把 [LiteLLM](https://github.com/BerriAI/litellm) 部署成
华为云上的高可用、OpenAI 兼容 AI 网关。

![license](https://img.shields.io/badge/license-Apache--2.0-blue)
![terraform](https://img.shields.io/badge/terraform-%3E%3D1.17-623CE4)
![litellm](https://img.shields.io/badge/litellm-v1.106.3-1f6feb)

![参考架构](docs/architecture.zh-CN.png)

<sub>部署中状态：堡垒机的 EIP 是唯一的公网地址，验证完成后由 <code>deploy.sh seal</code> 删除；
其余全为私有——内网 ELB 由 CCE Ingress（默认）或 Envoy Gateway 插件
（<code>elb_mode = gateway</code>）创建，CCE 无公网端点，默认不出网（VPCEP 或 NAT 可选）。按 Landing Zone 网络与安全分区绘制，说明见 <a href="docs/architecture.md">docs/architecture.md</a>。
可编辑源文件：<a href="docs/architecture.zh-CN.drawio">中文 .drawio</a> 和
<a href="docs/architecture.drawio">英文 .drawio</a>；图中规格、网段、版本取自
<code>deploy-inputs.yaml</code>。</sub>

## 这是什么

LiteLLM 用一个 OpenAI 兼容端点统一 100+ 模型提供商，提供虚拟 Key、预算、
用量统计、故障转移和管理后台。本仓库按平台团队真正上线的方式部署它：

| 组件 | 实现 |
|---|---|
| 计算 | CCE（Kubernetes），3 个控制面 master + 每 AZ 一个工作节点池（验证时 `cce.s2.large`，3 × `x1.8u.16g`） |
| 入口 | 只用内网 ELB。**Ingress 模式**（默认）：CCE Ingress 创建，弹性 L7 规格，支持 TLS/ACL；**Gateway 模式**：CCE Envoy Gateway 插件创建，弹性 **L4** 规格，HTTPRoute + Envoy 响应头策略；默认 HTTP 80，配 CSMS 证书走 HTTPS 443，无监听器 ACL |
| 状态 | RDS for PostgreSQL 16，跨 2 AZ 主备 |
| 缓存/限流 | DCS for Redis 7，跨 2 AZ 主备 |
| 出网 | 默认不出网（完全内网）。可选 NAT 网关 + SNAT（`model_endpoint_mode: nat`）或 ModelArts VPC 终端节点（`vpcep`） |
| 密钥 | CSMS + 每次部署随机生成，不入库 |
| 加密 | KMS 加密 RDS 卷与 CCE 节点盘 |
| 可观测 | LTS 采集 ELB 访问日志和容器标准输出，可选 CES 告警 + SMN |
| 混合云 | 可选 VPN 网关（隧道手工对接） |
| 内网推理 | 可选 ModelArts VPCEP 私网接入 |

全部资源由 Terraform 管理：`plan` 可以先看全量变更，模块可被其他项目复用。

## 架构

```mermaid
flowchart LR
  C["VPC 内客户端<br/>业务子网 / 对等连接"] -->|80 / 443| ELB["内网 ELB · 私网 IP<br/>归属：CCE Ingress 或 Envoy Gateway"]
  ELB --> ING["Ingress 模式<br/>CCE Ingress 控制器"]
  ELB --> EG["Gateway 模式<br/>Envoy Gateway 插件<br/>HTTPRoute + Lua 响应头策略"]
  ING --> SVC["Service（ClusterIP）"]
  EG --> SVC
  subgraph VPC["VPC 10.0.0.0/21 · 无公网入口"]
    SVC --> P1["pod · AZ-d"]
    SVC --> P2["pod · AZ-e"]
    SVC --> P3["pod · AZ-f"]
    P1 & P2 & P3 --> RDS[("RDS PG 16 主备")]
    P1 & P2 & P3 --> DCS[("DCS Redis 7 主备")]
    P1 & P2 & P3 -.->|默认不开| NAT[NAT]
  end
  OP["运维 PC"] -->|SSH 22| BAST["堡垒机<br/>唯一公网 EIP"]
  BAST -.kubectl/helm.-> P1
  NAT -.-> MaaS["ModelArts / MaaS"]
  NAT -.-> EXT["外部模型 API"]
```

Pod 运行在容器隧道网络（`overlay_l2`，`172.16.0.0/16`），VPC 不为该网段配路由：
Pod 访问 RDS/Redis 时源地址被转换为节点地址，所以data 子网只放行app 子网。

请求路径：VPC 内客户端 → 内网 ELB → 当前模式的数据面 → Service → 三个 Pod 之一
→ 经可选的 NAT 或 ModelArts VPCEP 调用模型。Ingress 模式的数据面是 CCE Ingress 控制器；
Gateway 模式是 Envoy Gateway 插件。Gateway 还会做响应头白名单：上游 21 个
`x-litellm-*` 全部丢弃，`x-litellm-call-id` 改名为 `x-hwc-call-id`。集群外唯一入口是
堡垒机（公网 EIP），它只用于 helm/kubectl 和排障。Pod 无状态，需要跨故障保留的数据
都在 RDS/Redis。

## 快速开始

> 下文所有命令都在**仓库根目录**执行（提示符是 `.../huaweicloud-ha-litellm-deploy$`）。已经 `cd scripts` 进去了就用 `./creds.sh`，而不是 `creds.sh`——`.` 不在 PATH 里。

### 三个阶段

| 阶段 | 你要给的 | 命令 | 完成判据 |
|---|---|---|---|
| **1 参数** | 运行 `./scripts/fill-inputs.sh` 回答 4 个问题（只改 `deploy-inputs.yaml` 这 4 行，逐项说明见 [`docs/phase1-inputs.md`](docs/phase1-inputs.md)） | `preflight` → `plan` | 0 blocking，plan 摘要经你确认 |
| **2 基线** | 无（模型不参与） | `apply-infra` → `deploy-app` → `gateway`（或 `ingress`）→ `verify` | readiness 显示 `db: connected`；`/v1/models` 返回 **200 + 空数组** |
| **3 模型** | `models.yaml`：模型 + fallback | `models --check` → `models --apply` | 模型列表正确、一次真实 completion、fallback 双向生效 |

每阶段可直接粘贴的提示词在 [`docs/prompts.md`](docs/prompts.md)。

三阶段都验收通过后做**收尾封网**：`CONFIRM=yes ./scripts/deploy.sh seal` 删除堡垒机 EIP，之后 VPC 内没有任何公网入口（这是这套设计的最终形态）。需要再运维时 `unseal` 重开，IP 会变。

模型单独成阶段的原因：它变更最频繁，而 `terraform apply` 不该为了加一个模型跑一遍。第 2
阶段部署的是「没有任何上游也能跑通」的网关，这样 `/v1/models` 返回空数组才是控制面的
真实信号，而不是被模型配置掩盖。

### 第 0 步：工具链（一分钟）

新机器一条命令完成预装和本机检查：

```bash
./scripts/deploy.sh setup            # 安装缺失工具，然后 host-check
```

`setup` 会先打印要安装的内容；`DRY_RUN=1 ./scripts/deploy.sh setup` 只预览。
也可以继续单独使用 `install-tools.sh`。

Windows 第一次先安装/检查 WSL2，再使用 wrapper：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-setup.ps1 -Install
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 setup
```

wrapper 会检查 WSL2、发行版和仓库路径，再在 WSL 内执行同一 stage。只能调用
`cmd.exe` 的 agent 可用 `scripts\windows-deploy.cmd host-check`。完整安装、
Hermes/DeepSeek 接入和环境检查顺序见 [`docs/windows.zh-CN.md`](docs/windows.zh-CN.md)。

`host-check` 是任何云操作之前的门禁；它额外检查 `/mnt/c` 下的 checkout、不可写的
runtime home、缺失的 ssh 工具。这些检查依据的现场经验在
[`docs/deployment-optimizations.md`](docs/deployment-optimizations.md) 第 6、8、9、10 节。

### 生产版（CCE 高可用）——受支持的路径

```bash
./scripts/creds.sh set          # 专用 IAM 用户的 AK/SK → $LITELLM_DEPLOY_HOME/secrets/hw.env（已 gitignore）
$EDITOR deploy-inputs.yaml      # 另一个需要改的文件

./scripts/deploy.sh preflight   # 校验参数并渲染 $LITELLM_DEPLOY_HOME/out/
./scripts/deploy.sh plan        # 生成 plan，不做任何变更
#   ◄── 人工看完 plan 再继续
./scripts/deploy.sh apply-infra # 20–40 分钟，主要是 CCE
#   或：./scripts/deploy.sh apply-stream（同一份 plan，逐资源实时进度）
./scripts/deploy.sh bastion-key           # 生成堡垒机私钥（0600）
./scripts/deploy.sh bastion-check --prepare   # 检查并预下载堡垒机上的 kubectl/helm/包
./scripts/deploy.sh --remote deploy-app   # 在堡垒机上跑 helm
./scripts/deploy.sh gateway               # elb_mode=gateway：等 Programmed + 私网 ELB IP
# 或：./scripts/deploy.sh ingress          # elb_mode=ingress（默认）：收敛 CCE Ingress
#     CONFIRM=yes ./scripts/deploy.sh elb-logs   # 再把这个 ELB 的访问日志绑定到 LTS
./scripts/deploy.sh --remote verify       # 在堡垒机上做 smoke
./scripts/deploy.sh verify-ui             # 通过堡垒机取 HTML + 截图取证

./scripts/handoff.py scrub && ./scripts/handoff.py check   # 测完清场，必须输出 clean
```

`creds.sh` 是凭据的唯一落盘位置；已经 export 的 `HW_ACCESS_KEY` / `HW_SECRET_KEY`
优先级更高，所以 CI 不需要文件。客户交付时把 `./scripts/handoff.py form` 的输出发过去，
上面写明了每个值填到哪，不会要求在聊天窗口里贴密钥。

`--remote` 的原因：VPC 外的机器既连不上集群（CCE 无公网端点），也访问不到
网关（ELB 是私网）。堡垒机是唯一有公网 IP 的主机，所以集群内动作都在那里执行，
它需要 `kubectl`、`helm`（以及 curl/tar/jq），不需要 Terraform 和 AK/SK。
可重复交付时把工具预装进私有 IMS 镜像并设置 `bastion_image_name`，bootstrap 会
跳过下载；helm 没有预装时优先走华为云镜像，kubectl 仍走 `dl.k8s.io` 是慢路径。
`bastion-check --prepare` 是显式的预下载步骤：只安装缺失的工具，避免在
`deploy-app` 阶段才发现堡垒机环境不全；不要把本机二进制拷到堡垒机。

入口阶段：`gateway` 对应 `elb_mode = gateway`（CCE Envoy Gateway 插件），等
`Programmed=True`，从 Gateway 状态读 ELB 私网 IP，再证明 readiness；`ingress`
对应默认的 `elb_mode = ingress`，因为 `kubernetes.io/elb.autocreate` **不可修改**：
改子网、可用区、端口或规格都会被 API 拒绝，旧的 ELB 继续服务。该阶段把集群现状
和渲染出的 bundle 对比，不一致就删除重建，再通过私网 IP 访问
`/health/readiness` 证明真的通了；加 `--check` 只报告漂移、不做变更。`verify-ui`
则通过堡垒机抓 `/ui/` 并用无头 Chrome 截图，让「已部署」有产物可查，而不是只看
Pod 数量。

模型端点和 KEY 分开管理：端点写在第 3 阶段的 `models.yaml`，KEY 写在
`$LITELLM_DEPLOY_HOME/secrets/app.env`（已 gitignore），YAML 里只用 `api_key_env` 引用变量名：

```bash
cat > $LITELLM_DEPLOY_HOME/secrets/app.env <<'EOF'
GLM_API_KEY=sk-...
DEEPSEEK_API_KEY=
EOF
```

留空表示该端点免认证。**不要把 KEY 写进 `deploy-inputs.yaml`。**

### 只改两处：变量清单 + 可直接粘贴的提示词

**运行时目录在仓库外。** 生成物和凭据都不落进仓库：

```
~/.litellm-deploy/           # 默认值，可用 LITELLM_DEPLOY_HOME 覆盖
  secrets/hw.env             # AK/SK（creds.sh set 写入，0600）
  secrets/app.env            # 模型 provider KEY
  out/                       # helm-values、preflight.json、apply-timeline.jsonl、验证产物
  state/                     # 堡垒机私钥、分阶段 plan、handoff 备份
```

这样 `zip -r`、误 `git add -f`、或把目录共享给别人，都不会把密钥带出去；仓库里只有代码和 `.example` 模板。

**必填清单**（其余变量都有默认值，全量见 `docs/inputs-guide.md`）：

| 变量 | 在哪 | 说明 |
|---|---|---|
| `project_name` | `deploy-inputs.yaml` | 所有资源名的前缀，3–24 位小写 |
| `region` | `deploy-inputs.yaml` | 例如 `cn-southwest-2` |
| `owner` | `deploy-inputs.yaml` | 负责人，写进资源标签 |
| `bastion_ssh_cidrs` | `deploy-inputs.yaml` | 允许 SSH 堡垒机的公网出口 IP（唯一接受公网段的地方），通常是执行部署的这台客户端的出口 IP |
| `client_cidrs` / `admin_cidrs` | `deploy-inputs.yaml` | 谁可以**调用**网关 / 谁可以**访问 Admin UI** 的源网段，见下方说明 |
| `HW_ACCESS_KEY` / `HW_SECRET_KEY` | `$LITELLM_DEPLOY_HOME/secrets/hw.env` | 由 `./scripts/creds.sh set` 交互写入；四种给法、报错对照、清理验证见 [`docs/credentials.zh-CN.md`](docs/credentials.zh-CN.md) |
| 模型 KEY | `secrets/app.env` | 变量名与模型条目的 `api_key_env` 对应 |

**`client_cidrs` / `admin_cidrs` 是什么，要不要动？**

这两个是「谁可以访问」的**来源**网段。**Ingress 模式**下写进 ELB 监听器的 443 白名单；**Gateway 模式**下 Envoy 创建的 ELB 没有监听器 ACL，这两个值不会在 LB 生效，来源限制是 VPC 级。需要 LB 层白名单就选 Ingress。它们**不是让你新建网段**：

- `client_cidrs`：允许调用推理接口（`/v1/chat/completions`）的源网段。业务系统在哪个子网，就把它加进来。
- `admin_cidrs`：允许访问 Admin UI 与密钥管理 API 的源网段，应比 `client_cidrs` 窄。必须同时覆盖 ops 子网（堡垒机，`10.0.3.0/24`）和 access 子网（ELB 私网IP，`10.0.0.0/24`），漏掉 access 子网时堡垒机 `curl` 会一直挂住而不报 403。
- 两者都必须是 VPC 内私网地址（可以是对等连接、VPN 对端网段），公网段会被 preflight 直接拒绝。
- **可以不补**：默认值就是 `10.0.3.0/24`（运维子网），含义是「只有堡垒机能访问」，自测完全够用。等业务接入时再把业务子网 CIDR 加进 `client_cidrs`，不需要为了部署先去规划一个新网段。
- 一个容易踩的点：调用方如果也跑在这个 CCE 集群里（`overlay_l2` 容器网络），出 VPC 前会被 SNAT 成节点 IP，所以要把 app 子网（默认 `10.0.1.0/24`）加进 `client_cidrs`，否则集群内的应用调自己的网关会被拒。

**给 agent 的提示词**（改掉参数就能直接粘贴）：

```text
在仓库 huaweicloud-ha-litellm-deploy 中部署 LiteLLM 到华为云，按 AGENTS.md 的
preflight → plan → 人工确认 → apply-infra → deploy-app → verify 循环执行。

我的参数：
  project_name=acme-litellm
  region=cn-southwest-2
  owner=platform-team
  # 谁可以 SSH 堡垒机：执行本提示词的客户端（agent 所在机器）的公网出口 IP
  bastion_ssh_cidrs=["<执行本提示词的客户端公网出口IP>/32"]
  # 谁可以调用网关 / 访问 Admin UI：VPC 内私网段，是「来源」不是新建网段
  # 不填就沿用默认 10.0.3.0/24（只有运维子网，够自测）
  client_cidrs=["10.0.3.0/24"]
  admin_cidrs=["10.0.3.0/24"]
  （模型不在这个提示词里：第 2 阶段跑完再单独配，见下方第 3 阶段）

规则：
1. 不要向我索要 AK/SK：我会自己执行 ./scripts/creds.sh set（隐藏输入，
   写入 ~/.litellm-deploy/secrets/hw.env），或在同一个 shell 里 export。
   你不要读取、打印或写入这两个值。
2. 先跑 preflight，把 FAIL 项一次问完；然后只跑到 plan，把摘要给我确认。
3. 我说「确认」之后再 apply-infra，过程中用 apply-stream 汇报进度。
4. 任何阶段失败就停下，报阶段名和原始错误；不要绕过检查，也不要用公网 EIP/NAT 绕问题。
5. 收尾跑 handoff.py scrub && check，必须输出 clean。
```


**运行环境**

| 环境 | 状态 | 说明 |
|---|---|---|
| Linux / macOS | ✅ 支持 | 脚本是 bash + POSIX 工具，这是原始开发环境 |
| Windows + WSL2 | ✅ 推荐 | 在 WSL 里 clone，并装 terraform / helm / kubectl / python3 / jq |
| Windows + Git Bash | ⚠️ 未验证 | 路径转换和 `chmod` 与 Linux 不一致，可能在中途才失败 |
| Windows 原生 PowerShell / cmd | ✅ 通过 wrapper 支持 | `scripts\windows-deploy.ps1` 检查 WSL2 后在 Ubuntu 中执行；仍不是原生 Bash 移植 |

部署本身跑在云上的 Linux（CCE 节点、堡垒机），和客户端装什么系统无关；限制只在你敲命令的这一侧。

缺工具不用手工找：

```bash
./scripts/install-tools.sh --check    # 只检查，缺什么列什么
./scripts/install-tools.sh            # 装 terraform 1.17 / helm 3.16 / kubectl 1.37 / jq / curl / unzip / python3
DRY_RUN=1 ./scripts/install-tools.sh  # 只打印命令，不动系统
```

更省事的做法是把 agent 本身跑在一台云上 Linux 虚机里（Hermes on ECS 最便宜）：`apply-infra` 要连续跑 20–40 分钟，笔记本休眠、VPN 抖动、跨时区 SSH 断线都会变成“中途失败但看不出原因”。

### 单机版（vm-single，约 10 分钟）——仅评估

```bash
cp terraform/examples/vm-single/terraform.tfvars.example terraform/examples/vm-single/terraform.tfvars
$EDITOR terraform/examples/vm-single/terraform.tfvars   # 改 allowed_ingress_cidrs

terraform -chdir=terraform/examples/vm-single init
terraform -chdir=terraform/examples/vm-single apply
```

实例会自动装 Docker，启动 PostgreSQL 16、Redis 7 和 LiteLLM，访问
`http://<eip>:4000`。单点、明文 HTTP、密钥经 cloud-init 下发，
**不要放生产 Key**，也不要指望它和生产版行为一致。

主密钥在 CSMS 和 Terraform 输出里：

```bash
terraform -chdir=terraform/examples/cce-ha output -json app_env | jq -r .LITELLM_MASTER_KEY
```

## 创建的资源

| 资源 | 默认值 | 说明 |
|---|---|---|
| VPC + 5 个子网 | `10.0.0.0/21` | access（ELB 前端）、app（工作节点）、data、ops、vpce /26 |
| CCE 集群 | `cce.s2.large`，v1.36 | 3 个 master，`overlay_l2`；每个可用区一个节点池 |
| 工作节点 | 3 × `x1.8u.16g` | 每台 8 vCPU / 16 GiB |
| RDS PostgreSQL | `rds.pg.n1.xlarge.2.ha` | 跨两个可用区主备 |
| DCS Redis | `redis.ha.xu1.large.r2.2` | 跨两个可用区主备 |
| ELB（ingress 模式） | 弹性 L7，2 AZ | 由 CCE Ingress 创建；仅私网 IP |
| ELB（gateway 模式） | 弹性 **L4** `L4_flavor.elb.pro.max`，2 AZ | 由 Envoy Gateway 插件创建；HTTP/80；无监听器 ACL |
| NAT | 小型，100 Mbit/s EIP | VPC 的 SNAT；可选 |
| KMS | 1 个密钥，90 天轮换 | RDS 卷 + 节点盘；别名带两位后缀 |
| CSMS | 5 个凭据 | 主密钥、盐密钥、数据库、Redis、Grafana 管理员 |
| LTS | 保留 30 天 | ELB 访问日志、容器 stdout（所有命名空间） |
| 告警 | 默认关闭 | 需显式启用，见 `enable_alarms` |

## 版本基线

固定 **LiteLLM `v1.106.3`**（2026-10-24 发布，写作时最新稳定版）：

- 包含 1.106.3 起更换的 cosign 签名密钥，镜像验签与上游一致；
- 包含本仓库自动化的迁移 + SpendLogs 索引行为（独立迁移 Job，
  Pod 侧 `DISABLE_SCHEMA_UPDATE=true`）。

版本号只在 `litellm_version` 和 chart `values.yaml` 两处。升级与回滚流程见
[docs/operations.zh-CN.md](docs/operations.zh-CN.md)。

## 安全模型

- **仓库和 tfvars 里没有静态凭据**：AK/SK 放在 `$LITELLM_DEPLOY_HOME/secrets/hw.env`（已 gitignore、
  `chmod 600`，由 `creds.sh` 写入）或环境变量里；`handoff.py check` 只要还留着就报错。
- **所有密码每次部署随机生成**：数据库/Redis 24 位，主密钥/盐密钥 48 位。
- **`LITELLM_SALT_KEY` 带 `prevent_destroy`**：它加密数据库里的 provider
  凭据，换了就解不开。
- **Ingress 模式下 TLS 在 ELB 终结**，`enable_https = false` 只用于实验环境。
  Gateway 模式默认 HTTP 80，配 CSMS 证书走 HTTPS 443；Envoy 创建的 ELB 没有监听器 ACL，来源限制是 VPC 级。
- **Provider Key 只进 Kubernetes Secret**，不进 Helm values。
- **数据面仅 VPC 可达**：RDS/DCS 不绑公网 IP，安全组只放行 VPC 网段。

完整清单见 [docs/security.zh-CN.md](docs/security.zh-CN.md)。

## 目录结构

`docs/index.md` 是权威的文件地图：每个脚本、模块、文档负责什么，什么问题该看哪一篇。概览：

| 路径 | 作用 |
|---|---|
| [`terraform/modules/`](terraform/modules) | 10 个模块：`maas-network`、`bastion`、`cce`、`elb`、`postgres`、`redis`、`observability`、`vpcep`、`vpn`、`naming` |
| [`terraform/examples/cce-ha/`](terraform/examples/cce-ha) | 生产：CCE + RDS + DCS + 由 CCE Ingress 或 Envoy Gateway 插件创建的 ELB |
| [`terraform/examples/vm-single/`](terraform/examples/vm-single) | 单机实验：一台 ECS + 本地 PostgreSQL / Redis |
| [`charts/litellm/`](charts/litellm) | Helm chart（迁移 hook、PDB、探针、拓扑打散；config 由 values + 参数渲染） |
| [`scripts/`](scripts) | 部署引擎：preflight/plan/apply、helm 交接、Ingress/Gateway 收敛、镜像同步、销毁 |
| [`docs/`](docs) | 架构、部署、运维、安全、成本、排障、文件地图 |
| [`monitoring/`](monitoring) | AOM 告警规则 + Grafana 看板 + 接入说明 |
| [`skills/`](skills) | agent skill（部署流程），`make skill-install` 安装 |

完整清单见 [docs/index.zh-CN.md](docs/index.zh-CN.md)。

## 验证状态

两类证据分开列。

**离线验证**（不需要云凭据，`make validate`）：

- **10 个模块 + 2 个示例**的 `terraform fmt -check` / `terraform validate`，
  Terraform 1.17.0，provider `huaweicloud/huaweicloud` **1.101.0**；
- chart 的 `helm lint` / `helm template`，含迁移 hook 与 Ingress；
- 所有脚本通过 `shellcheck`；文档链接、中英 README 链接一致性、
  `docs/index.md` 文件地图完整性；
- 监控资产：告警规则里的每个指标都能在看板中找到。

**真实账号验证**——在 `cn-southwest-2` 完整跑通两次，随后销毁：

- 2026-11-26，**Ingress 模式**：`cce-ha` 按 edge → data → compute → cache → ops
  分阶段 apply，CCE 3 节点跨 AZ、RDS/DCS 主备；迁移由 Helm hook 完成；3 个副本
  通过 Ingress 自建 ELB 响应 readiness 与 `/v1/models`；`/ui/` 返回 SPA；关闭 NAT
  后 Pod 仍可服务；destroy 后工程资源归零。
- 2026-11-27，**Gateway 模式**：CCE Envoy Gateway 插件（1.0.52）创建内网 ELB；3 个
  LiteLLM 副本 + Envoy 数据面运行；用两个 mock 模型验证响应头白名单——上游 21 个
  `x-litellm-*` 只剩 `x-hwc-call-id`，JSON/SSE 都返回约定 200 字，错误响应无 LiteLLM
  签名；readiness、`/v1/models`、`/ui/`、`tests/mock-llm/verify.sh` 全部通过；
  `terraform destroy` 删除 49 个受管资源，`state list` 为空。完整证据见
  [`docs/verification-report-2026-11-27.zh-CN.md`](docs/verification-report-2026-11-27.zh-CN.md)。

**未验证**，明确标注：

- `cn-southwest-2` 以外的区域（endpoint、规格编码、CCE 版本）；
- TLS 路径——两次测试都使用 HTTP 监听，未接 SCM 证书；
- **Gateway 模式的监听器 ACL**——Envoy 创建的 ELB 没有 `elb.acl-*`，来源限制在
  VPC 级；需要 ELB ACL/TLS 时选 Ingress 模式；
- 经 VPCEP 访问 ModelArts / MaaS（`vpcep` 模块）——Gateway 测试用的是本地 mock 上游；
- AOM 告警实际触发（Cloud Eye 指标名因区域而异，告警默认不启用）；
- `vm-single` 单机示例，以及 `--remote all` 一次跑完的路径。

你账号里的第一次 `terraform plan` 仍然是真正的验收。

## 文档

| 文档 | 内容 |
|---|---|
| [docs/index.zh-CN.md](docs/index.zh-CN.md) | **先看这篇**：哪个问题看哪篇文档，以及仓库里每个文件的职责（[English](docs/index.md)） |
| [docs/architecture.zh-CN.md](docs/architecture.zh-CN.md) | 组件、故障域、请求链路、升级流程（[English](docs/architecture.md)） |
| [docs/architecture.png](docs/architecture.png) | 可视化架构（部署中状态），另有 [英文 drawio](docs/architecture.drawio) 和 [中文 drawio](docs/architecture.zh-CN.drawio) |
| [docs/verification-report-2026-11-27.zh-CN.md](docs/verification-report-2026-11-27.zh-CN.md) | Gateway 模式真实证据：响应头、mock 模型、耗时、缺陷（[English](docs/verification-report-2026-11-27.md)） |
| [docs/deployment.zh-CN.md](docs/deployment.zh-CN.md) | 前置条件、IAM、凭据、逐步部署（[English](docs/deployment.md)） |
| [docs/windows.zh-CN.md](docs/windows.zh-CN.md) | Windows/WSL2、PowerShell wrapper、Hermes/DeepSeek 接入、检查顺序（[English](docs/windows.md)） |
| [docs/operations.zh-CN.md](docs/operations.zh-CN.md) | 扩缩容、升级、回滚、备份恢复、密钥轮换（[English](docs/operations.md)） |
| [docs/security.zh-CN.md](docs/security.zh-CN.md) | 密钥、网络、TLS、镜像验签、IAM、谁可以调用（[English](docs/security.md)） |
| [docs/sa-checklist.md](docs/sa-checklist.md) | 可勾选的规划清单：网络、外网边界、数据、加密、上线 |
| [docs/permissions.zh-CN.md](docs/permissions.zh-CN.md) | IAM 最小权限清单、CCE 委托、策略命名（`*FullPolicy`）（[English](docs/permissions.md)） |
| [docs/inputs-guide.md](docs/inputs-guide.md) | 参数怎么填，模型列表怎么写 |
| [docs/manual-deployment.md](docs/manual-deployment.md) | 不用 Terraform 时的手工控制台步骤 |
| [docs/upgrade-procedure.md](docs/upgrade-procedure.md) | 版本升级必须走的流程 |
| [monitoring/README.md](monitoring/README.md) | LTS 日志、AOM 指标、告警导入、本机 Grafana |
| [monitoring/alerting-rules.yaml](monitoring/alerting-rules.yaml) | AOM 告警规则（可用性/延迟/错误/饱和） |
| [monitoring/grafana-dashboard.json](monitoring/grafana-dashboard.json) | Grafana 看板（对接 AOM 的 Prometheus 端点） |
| [skills/litellm-huaweicloud-deploy/SKILL.md](skills/litellm-huaweicloud-deploy/SKILL.md) | agent skill：阶段流程、堡垒机交接、故障路由 |
| [docs/cost.zh-CN.md](docs/cost.zh-CN.md) | 资源清单、参考价格、降本手段（[English](docs/cost.md)） |
| [docs/troubleshooting.zh-CN.md](docs/troubleshooting.zh-CN.md) | 现象 → 原因 → 处理（[English](docs/troubleshooting.md)） |
| [docs/deployment-optimizations.md](docs/deployment-optimizations.md) | 真实部署的 22 个坑位：现象、根因、修法 |
| [docs/modelarts-intranet.zh-CN.md](docs/modelarts-intranet.zh-CN.md) | 通过 VPCEP 私网调用 ModelArts（[English](docs/modelarts-intranet.md)） |
| [docs/huaweicloud-regions.zh-CN.md](docs/huaweicloud-regions.zh-CN.md) | Region、Endpoint、AZ 规律、规格编码（[English](docs/huaweicloud-regions.md)） |
| [docs/credentials.zh-CN.md](docs/credentials.zh-CN.md) | AK/SK 的四种提供方式、优先级、报错处理、清除验证（[English](docs/credentials.md)） |

## 许可证

Apache-2.0。LiteLLM 本身是 MIT 许可，本仓库不内联其代码。
