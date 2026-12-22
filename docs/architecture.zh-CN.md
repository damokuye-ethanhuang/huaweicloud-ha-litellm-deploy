> [English](architecture.md) | **中文**

# 架构

## 架构图

`architecture.png`（英文）、`architecture.zh-CN.png`（中文）以及可编辑源文件 `architecture.drawio` / `architecture.zh-CN.drawio` 是拓扑图，嵌在两份 README 顶部。图按**华为云 Landing Zone 网络与安全分区**绘制（不画账号边界）：骨干互联区（企业路由器 ER、云防火墙 CFW）、公网接入区（DMZ VPC，统一 EIP / NAT / 上网代理）、业务区（本仓库创建的 VPC）以及托管云服务。图中是**部署时**状态：堡垒机 EIP 还在，之后由 `deploy.sh seal` 删除。

颜色与线型约定：蓝色区域 = 本仓库创建；黄色虚线 = 企业侧、不由本仓库创建；灰色虚线 = 可选、默认关闭；红框列出代码与 Landing Zone 布局的差异；橙色 **[未自动化]** 标出仓库目前没有配置的部分。

图是静态的，部署脚本不会重新生成它。拓扑变化后，用同样的方式修改两份 `.drawio` 源文件，并以 2 倍缩放导出两张 PNG，例如用 draw.io 桌面版 CLI：`drawio -x -f png -s 2 -o docs/architecture.png docs/architecture.drawio`。同时更新标题里的日期。

图中陈述的内容如下，读者可以对照代码核实：

| 图中元素 | 以此为准 |
|---|---|
| 所有入口模式的端口规则：有证书 HTTPS 443，无证书 HTTP 80 | `scripts/render-helm-values.py`；Gateway 证书来自 `gateway_tls_csms_secret_name` |
| Pod 端口：Service 上的 API 4000，不经 Service 的指标端口 4001 | `templates/deployment.yaml`、`templates/service.yaml`、`values.metrics` |
| NetworkPolicy：4001 只接受来自采集器命名空间的访问 | `templates/networkpolicy.yaml` |
| Envoy `/metrics` → 404 和响应头白名单（Gateway 模式） | `charts/litellm/files/response_headers.lua` |
| data 安全组：5432 / 6379 只放行 app、ops 子网 | `terraform/modules/maas-network` |
| 堡垒机不落盘保存任何机密；EIP 由 `seal` 删除 | `scripts/remote-deploy.sh`（`remote_secure`）、`scripts/deploy.sh seal` |
| 仅当 `model_endpoint_mode = nat` 时有 NAT；VPCEP、VPN 可选，默认关闭 | `deploy-inputs.yaml`、`terraform/examples/cce-ha/variables.tf` |
| 日志由 Terraform 接入 LTS：所有命名空间的容器 stdout；ELB 访问日志（standalone 随 apply，ingress 跑 `deploy.sh elb-logs`，gateway 的四层 ELB 没有） | `terraform/examples/cce-ha/main.tf`、`terraform/modules/observability` |
| 未自动化：CCE 监控插件采集 :4001、AOM 告警规则导入 | `monitoring/README.md` |
| 工作节点 `x1.8u.16g`，每个可用区一个 | `deploy-inputs.yaml` 的 `node_flavor`、Terraform `cce_node_flavor` 默认值 |
| 与 Landing Zone 的差异：VPC 未挂 ER、NAT 建在业务 VPC 内、堡垒机 EIP 不经 ER / VPN | 图中红框；代码里没有任何挂 ER 的资源 |

## 组件清单

| 层 | 资源 | 作用 |
|---|---|---|
| 入口（Ingress 模式） | 独享型内网 ELB，弹性 L7 规格，双可用区；由 CCE Ingress 控制器创建 | 无 EIP。监听器白名单（由 `client_cidrs` / `admin_cidrs` / ops 子网组成的 VPC IP 地址组）决定谁能访问 ELB 私网 IP。TLS 在 ELB 上终结 |
| 入口（Gateway 模式） | CCE **Envoy Gateway** 插件，内网 ELB 由 `EnvoyProxy` 注解创建，弹性 **L4** 规格 | 无 EIP、无公网监听器。Envoy 数据面执行 Gateway API 路由和 Lua 响应头白名单。该模式没有监听器 ACL；默认 HTTP 80，配 CSMS 证书走 HTTPS 443 |
| 公网入口 | 堡垒机上的一个 EIP，位于 ops 子网 | 互联网上唯一的地址；仅 SSH，且只允许来自 `bastion_ssh_cidrs` |
| 计算 | CCE 集群（实测为 `cce.s2.large`、v1.36），三个工作节点（`x1.8u.16g`），每个可用区一个 | 能承受一个可用区丢失并重新调度 Pod |
| 应用 | 3 个 LiteLLM 副本，每个 1 个 Uvicorn worker | 无状态；靠副本扩容 |
| 网关数据面 | Gateway 模式下的一个 Envoy Deployment（Envoy + shutdown manager） | 由 CCE 插件管理；以额外的容量开销换取 Envoy 策略能力 |
| 状态 | RDS PostgreSQL 16 主备，双可用区（实测为 `rds.pg.n1.xlarge.2.ha`） | 密钥、团队、预算、用量日志、配置 |
| 协调 | DCS Redis 7 主备，双可用区（实测为 `redis.ha.xu1.large.r2.2`） | 跨副本限流、路由状态、缓存 |
| 出网 | 默认无；可选 NAT 网关 + SNAT（`model_endpoint_mode = nat`） | 只有启用 NAT 时，私有 Pod 才能访问互联网上的模型 API |
| 私有模型 | VPCEP 终端节点子网 | 完全不出网即可访问 ModelArts/MaaS |
| 机密 | CSMS + 生成的密码 | 任何地方都没有静态凭据 |
| 密钥 | KMS | RDS 卷和节点盘加密。生成的别名带两位后缀，这样重建的测试环境不会与处于 7 天待删除窗口的密钥冲突 |
| 日志 | LTS：ELB 日志关联 + CCE stdout 采集（ICAgent） | 访问日志无需 agent；采集所有命名空间的容器日志 |
| 告警 | Cloud Eye → SMN → 邮件 | 需显式启用；指标名因区域而异 |

## 入口模式

`elb_mode` 是决定**谁拥有 ELB**、**哪个数据面处理请求**的唯一开关：

| 模式 | ELB 创建者 | 数据面 | TLS / 来源限制 |
|---|---|---|---|
| `ingress`（默认） | CCE ELB Ingress 控制器，依据 `kubernetes.io/elb.autocreate` | CCE Ingress → Service 节点端口 | 支持 ELB 监听器 TLS 和监听器 ACL |
| `gateway` | CCE Envoy Gateway 插件，依据 `EnvoyProxy` 注解 | Envoy Gateway → HTTPRoute → Service | 默认 HTTP 80，配 CSMS 证书走 HTTPS 443；**没有监听器 ACL**，访问控制在 VPC 级 |
| `standalone` | Terraform `module.elb` | 绑定到该 ELB 的任意 Service | 取决于外部使用方 |

### Ingress 路径

1. VPC 内的客户端访问 ELB 私网 IP（启用 TLS 时为 443）。
2. ELB 终结 TLS，转发到 Service 的节点端口。
3. kube-proxy 从三个 LiteLLM Pod 中选一个。
4. `/health/readiness` 把关流量；数据库连接异常的 Pod 会退出轮询。

ELB 与 Ingress 对象同生共死。该模式下 Terraform 不创建 ELB；私网 IP 以 `kubectl -n litellm get ingress` 为准。监听器白名单是由 `client_cidrs`、`admin_cidrs` 和 ops 子网组成的 VPC IP 地址组。

### Gateway 路径

1. VPC 内的客户端访问 Envoy 创建的 ELB 私网 IP 的监听端口（默认 **80**；配置了 CSMS 证书时为 443）。
2. CCE Envoy Gateway 插件此时已经协调好 `Gateway`（`<release>-gateway`）、`HTTPRoute`、`EnvoyProxy` 和 `EnvoyExtensionPolicy`。
3. Envoy 先应用 HTTPRoute，再应用 Lua 响应头策略：
   - 所有未明确保留的响应头都被删除；
   - 上游的 `x-litellm-call-id` 改名为 **`x-hwc-call-id`**；
   - 其他所有 `x-litellm-*` 头（模型 ID、费用、缓存键、重试次数等）都不会到达客户端。
4. Envoy 转发到 LiteLLM Service，之后的 Pod 路径与 Ingress 模式相同。

实测运行直接量出了差异：直接调用 LiteLLM Service 返回 **21 个 `x-litellm-*` 响应头**，而同一调用经 Envoy 创建的 ELB 只返回 `x-hwc-call-id`（外加标准的传输头）。见 [`docs/verification-report-2026-11-27.zh-CN.md`](verification-report-2026-11-27.zh-CN.md)。

Gateway 模式的取舍是有意为之的：

- **插件的 ELB 没有监听器 ACL。** Ingress 的 `elb.acl-*` 注解不生效。如果客户目前要求在负载均衡上强制 `client_cidrs`，请用 Ingress 模式，或在前面加安全组 / NACL。
- **TLS 可选，不支持 mTLS。** 监听器默认 HTTP 80；配置 CSMS 证书后为 HTTPS 443。
- **多一层数据面。** Envoy Deployment 占用集群容量，并增加一跳网络。
- **L4 弹性规格。** 数据面是 TCP `LoadBalancer` Service，所以 CCE 校验的是 `l4_flavor_name`（`L4_flavor.elb.pro.max`），而不是 Ingress 的 L7 规格。
- **策略错误时默认拒绝。** Lua 策略无效时，Envoy Gateway 会给该路由设置 500 直接响应；要确认 `EnvoyExtensionPolicy` 状态为 `Accepted`，而不只是 ELB 有响应。

## 网络分区

一个 VPC `10.0.0.0/21`，切成固定槽位，写错时 plan 直接失败，而不是悄悄与别的网段重叠：

| 子网 | CIDR | 承载 | 入方向 |
|---|---|---|---|
| access（**access = CCE 前端子网**） | /24 | 内网 ELB 私网 IP（由 Ingress 控制器或 Envoy Gateway 插件创建） | Ingress 模式：ELB 监听器放行 `client_cidrs`、`admin_cidrs`、ops 子网。Gateway 模式：VPC 内可路由，无监听器 ACL |
| app（**app 子网 = ELB 后端**） | /24 | CCE 工作节点；Gateway 模式下还有 Envoy 数据面 Pod | 来自 access 和 ops |
| data | /24 | RDS、DCS | 5432/6379 只接受来自 app 和 ops |
| ops | /24 | 堡垒机，以及将来的跳板机 | 来自 `bastion_ssh_cidrs` 的 SSH |
| vpce | /26 | ModelArts 终端节点网卡 | 可选，默认关闭 |

容器网络**不是**子网。`overlay_l2`（容器隧道网络：VXLAN + Open vSwitch）从 `pod_cidr`（默认 `172.16.0.0/16`）给 Pod 分配地址，按 /28 块分给节点。VPC 不路由这些地址，Pod 也不能用 EIP 或安全组，因此：

- Pod 到 VPC 的流量会做源地址转换为节点地址，所以 data 子网只放行 **app 子网**，不生成任何 `pod_cidr` 规则；
- 集群外无法直接访问 Pod IP，所以每个入口都是 Service 或 ELB 数据面；
- 三个网段（VPC `10.0.0.0/21`、容器 `172.16.0.0/16`、服务 `10.247.0.0/16`）不能重叠，plan 会拒绝落在服务网段内的容器 CIDR。

ops 子网是唯一可以访问 VPC 内一切的地方（ELB 80/443、PostgreSQL 5432、Redis 6379、CCE API 6443），因为排障就在这里做。其他任何流量都不跨区。

## 请求处理（两种模式通用）

ELB 数据面转发请求之后：

1. Pod 认证虚拟 Key。认证和用量元数据来自 PostgreSQL；限流计数和响应缓存来自 Redis。
2. 路由器选择模型部署；重试和 fallback 由 `models.yaml` 经渲染配置中的 `router_settings` 决定。
3. 请求经可选的 NAT 网关出去，启用私网推理时经 ModelArts VPC 终端节点出去。
4. 响应经同一数据面返回。Gateway 模式下由 Lua 过滤器在离开前做净化。

两个词很容易弄反，这里说明术语：**前端 / access 子网**是负载均衡私网 IP 所在（`vip_subnet_cidr_id`），**后端 / app 子网**是节点端口或 Envoy Pod 所在（`elb_virsubnet_ids`）。把 ELB 私网 IP 放进 app 子网也能工作，但会扩大影响面：面向客户端的地址会和节点共用一个子网。

`elb_mode = ingress` 或 `elb_mode = gateway` 时 Terraform 不创建 ELB，负载均衡分别归 Ingress 控制器或 Envoy Gateway 插件所有。`elb_mode = standalone` 保留 Terraform 管理的 ELB，用于必须由外部系统管理它的部署。

## 运维路径

```
operator PC ──ssh(22)──> bastion (ops subnet) ──> CCE API 6443 (kubectl/helm)
                                             ├─> ELB 80/443 (smoke test, Admin UI)
                                             ├─> RDS 5432 (psql)
                                             └─> DCS 6379 (redis-cli)
```

Terraform 在操作机上运行：它只与云 API 通信。所有需要*在 VPC 内*做的事（helm、kubectl、冒烟测试、查数据库）都在堡垒机上做。操作机是一台普通机器，按设计它到集群和网关私网 IP 没有路由。

堡垒机需要 kubectl、helm 和基本的 shell 工具（curl/tar/jq）。公共 Ubuntu 镜像仍要从 `dl.k8s.io` 下载 kubectl，在中国大陆很慢。因此 bootstrap 优先使用预装好这两个二进制的私有 IMS 镜像（`bastion_image_name`），镜像未提供 helm 时从华为云镜像源下载。把工具打进镜像是受支持的交接方式，从笔记本拷贝则不是。

## 故障域

| 故障 | 影响 | 恢复 |
|---|---|---|
| 一个 Pod 挂掉 | 无；还有两个 | Deployment 重建；readiness 把关流量 |
| 一个工作节点挂掉 | 其上的 Pod 重新调度 | CCE 重新调度；PDB 保证 2 个可用 |
| 一个可用区故障 | 损失一个节点和一个 ELB 可用区 | 其余两个可用区继续服务；RDS/DCS 主备切换 |
| RDS 主实例故障 | 切换期间写入暂停 | 托管切换到第二可用区的备实例 |
| RDS 不可达 | Readiness 503 → Pod 退出轮询 | 修复连通性；`allow_requests_on_db_unavailable` 有意**不**启用 |
| Redis 主节点故障 | 短暂的缓存 / 限流错误 | DCS 切换；网关继续服务 |
| Envoy Pod / 插件故障（Gateway 模式） | 所有入口流量失败；LiteLLM Pod 保持健康 | 检查插件 / Gateway 状态、Envoy Deployment，再看 `Programmed`；如果 Ingress 模式不是当前模式则不受影响 |
| Lua 策略错误（Gateway 模式） | Envoy 对所有路由返回 500 | 修复策略；状态必须为 `Accepted` |
| NAT 网关故障（启用时） | 无法访问外部模型 | 单 NAT 是已知限制；重建或再加一个 |
| 堡垒机不可达 | 无法做 VPC 内操作 | 控制台 VNC 仍可用；网关继续服务 |
| 发布版本有问题 | 滚动更新在 `maxUnavailable: 0` 处停住 | 回滚镜像；迁移不可逆 |

## 为什么用 CCE 而不是普通虚拟机

网关是无状态的，所以 Kubernetes 带来三样在虚拟机上写脚本实现代价很高的东西：无中断滚动更新、按 readiness 放行流量、节点故障后重新调度。虚拟机示例是给评估和无法运行集群的团队用的，不是生产拓扑。

## 职责边界

| 归 Terraform | 归 Helm |
|---|---|
| VPC、子网、安全组 | Deployment、Service、ConfigMap |
| CCE 集群和节点池 | PodDisruptionBudget、HPA（可选） |
| Envoy Gateway 插件的安装 / 版本（Gateway 模式） | Gateway、HTTPRoute、EnvoyProxy、EnvoyExtensionPolicy（Gateway 模式） |
| RDS、DCS、KMS、CSMS | 迁移 Job（pre-install/pre-upgrade hook） |
| Ingress 模式 ELB 经 Ingress 对象；Gateway 模式 ELB 经插件注解 | 探针、拓扑打散、资源限制 |
| 堡垒机 EIP、证书引用 | — |

这个划分在故障处理时很重要：换镜像是 Helm 操作，几秒完成；改数据库规格是 Terraform 操作，要几十分钟。

## 升级流程

```mermaid
flowchart LR
  A[Bump litellm_version] --> B[terraform plan/apply<br/>infra unchanged]
  B --> C[helm upgrade]
  C --> D[Migration Job<br/>--skip_server_startup<br/>DISABLE_SCHEMA_UPDATE=false]
  D -->|success| E[Rolling update<br/>maxSurge 1, maxUnavailable 0]
  D -->|failure| F[Release stops<br/>old pods keep serving]
```

网关 Pod 带 `DISABLE_SCHEMA_UPDATE=true` 运行。它们之间永远不会为应用 Prisma 迁移而竞争，失败的迁移也不会留下一个半升级的集群。

## 已知限制

- **单区域。** 多区域双活不在范围内；如有需要，LiteLLM 文档描述了共享数据库的多区域拓扑。
- **单 NAT 网关（启用时）。** 出网是一个可用区级依赖。
- **Gateway 模式没有监听器 ACL。** 来源限制仅在 VPC 级。需要负载均衡层的白名单时，选 Ingress 模式。
- **Gateway 模式不支持 mTLS。** TLS 是可选项（配 CSMS 证书走 HTTPS 443），双向认证尚未实现。
- **默认不自动扩缩容。** LiteLLM 副本要几分钟才能起作用，所以 HPA 需显式启用，且只基于 CPU。
- **Cloud Eye 告警需显式启用。** 指标名和维度因区域而异，猜测会导致第一次 apply 就失败。

## 术语对照（华为云 ↔ 本仓库）

华为云产品文档并不把负载均衡的地址叫 "VIP"：对应概念是负载均衡器的**私网 IP**，从**前端子网**分配。`vip_*` 只作为 API 字段名保留（`vip_address`、`vip_subnet_cidr_id`、`vip_port_id`），ELB FAQ 里提过一次 "virtual IP address"。本仓库的正文现在写 "ELB private IP"；部署脚本用 `ELB_IP` 表示同一个值。

| 本仓库 | 华为云英文 | 华为云中文 |
|---|---|---|
| ELB private IP（旧称 VIP） | private IP address of the load balancer, from the frontend subnet | 负载均衡器的私网IP（前端子网分配） |
| ELB | Elastic Load Balance (ELB) | 弹性负载均衡 |
| dedicated ELB | dedicated load balancer | 独享型负载均衡 |
| shared ELB | shared load balancer | 共享型负载均衡 |
| frontend subnet（`access` 子网） | frontend subnet | 前端子网 |
| backend subnet（`app` 子网） | backend subnet | 后端子网 |
| listener | listener | 监听器 |
| backend server group | backend server group | 后端服务器组 |
| health check | health check | 健康检查 |
| access control（白名单） | access control | 访问控制（白名单/黑名单） |
| EIP | Elastic IP (EIP) | 弹性公网IP |
| certificate | certificate | 证书 |
| add-on | add-on | 插件 |
| Gateway API | Gateway API | 网关API |
| Envoy Gateway | Envoy Gateway | Envoy 网关 |
| HTTPRoute | HTTPRoute | HTTP 路由 |
| EnvoyExtensionPolicy | EnvoyExtensionPolicy | Envoy 扩展策略 |
| L4 elastic flavor | elastic L4 specification | L4 弹性规格 |

来源：[ELB API V3 — CreateLoadBalancer](https://support.huaweicloud.com/intl/en-us/api-elb/CreateLoadBalancer.html)、[ELB — purchase a dedicated load balancer](https://support.huaweicloud.com/intl/en-us/usermanual-elb/elb_lb_000006.html)、[CCE — Envoy Gateway add-on](https://support.huaweicloud.com/intl/en-us/usermanual-cce/cce_10_1155.html)。

两个命名陷阱：

- Terraform 把前端子网叫 `access`，把后端子网叫 `app`。这是部署命名，不是华为云术语。
- `vip_subnet_cidr_id` 是**前端**子网 ID；`elb_virsubnet_ids` 是**后端**子网。两者对调会以 404 失败，而错误信息里两个字段名都不提。
