> [English](troubleshooting.md) | **中文**

# 故障排查

## Terraform

### `Error: Unsupported argument`

provider 的 schema 变了。本仓库每个模块都按 `huaweicloud/huaweicloud` 1.101.0 校验过；升级 provider 时，先运行 `terraform validate` 再 plan。

### CCE 创建超时

CCE 需要 20-40 分钟，模块允许 60 分钟。仍然超时时，到 CCE 控制台查看集群事件日志；常见原因是 EIP/ELB 配额耗尽，或该区域不支持这个 Kubernetes 版本。

### `flavor ... not found`

规格编码因区域而异。通过控制台或 `data.huaweicloud_rds_flavors` / `huaweicloud_dcs_flavors` 查询确认，然后更新 `terraform.tfvars`。默认值只在 `cn-north-4` 验证过。

### ELB plan 报 "Could not find an elastic L7 flavor"

该区域没有可用的 `L7_elastic_max` 规格。把 `elb_l7_flavor_id` 显式设为 ELB 控制台中的某个固定 L7 规格 ID。

### `enable_https requires certificate_id`

把证书上传到 SCM/ELB，将其 ID 填入 `certificate_id`；实验环境也可以设 `enable_https = false`。

### 堡垒机启动后没有 `kubectl`/`helm`

bootstrap 脚本通过 apt 和 `dl.k8s.io` 安装这两个工具，并以 `set -e` 运行。因此两条出方向规则是必需的：

- **TCP 80**：Ubuntu 原始软件源走明文 HTTP。
- **UDP 53**：VPC 解析器是 `100.125.x`，在 VPC 网段之外，只放行 VPC 网段的规则会挡住 DNS，所有下载都会以 `Temporary failure resolving 'repo.huaweicloud.com'` 失败。

`module.network` 现在两条都带了。要在不重建的情况下修复运行中的堡垒机：在机器上执行 `bash /var/lib/cloud/instance/user-data.txt`（先等 `cloud-init status` 不再是 `running`，否则 apt 被锁）。

### 堡垒机上 `root` 报 `Permission denied`

该镜像拒绝 root 密码登录。`admin_pass` 在创建时设置、密码存在 CSMS 里，但 SSH 仍回答 `Permission denied`；而且重置的密码要重启后才生效，有些变更管理流程不允许重启。

改用密钥：把 `bastion_public_key` 设为你的 `*.pub` 内容。Terraform 创建密钥对并绑定到实例。在已有堡垒机上轮换它需要替换实例（`-replace=module.bastion[0].huaweicloud_compute_instance.bastion`）；EIP 保留，私网 IP 不保留。

### `Unexpected initial node password format`

CCE 要求 8–26 个字符，至少覆盖小写、大写、数字、特殊字符中的**三类**，且只接受有限的特殊字符集（`!@$%^*-_=+?`）。`special = false` 的 `random_password` 只生成字母和数字两类，会被拒绝。示例因此固定了 `min_lower/min_upper/min_numeric/min_special = 1` 和一组 `override_special`。

### `panic: checkable object status report for unexpected checkable object var.xxx`

`-target` 与 `validation` 块一起使用时，Terraform 1.9.x 会间歇性崩溃：检查结果被上报给了一个已被 target 图排除的变量，上报代码随之 panic。panic 里点名的变量每次运行都不同（`var.metric_backend`、`var.aom_retention` 等），这正是判断依据：它是竞态问题，不是某个值填错了。

解决：使用 Terraform **≥ 1.17**（`terraform version`），根模块现在要求该版本。必须停在 1.9 时，避免使用 `-target`（直接运行扁平的 `terraform apply`），崩溃就会消失。

### `Error: Invalid target "module.x.resource_type"`

`-target` 需要包含资源自身名称的完整资源地址，例如 `module.cce.huaweicloud_cce_node.workers`，而不是 `module.cce.huaweicloud_cce_node`（那是类型，不是地址）。`module.postgres` 总能用，因为它是模块地址。

`module.elb` 只在 `elb_mode = standalone` 时可用。默认的 `elb_mode = ingress` 下该模块 `count = 0`，Terraform 以 "no matching objects" 拒绝这个 target，应改为 target `module.cce`。

## 应用部署

### Service 一直 `Pending`，没有外部 IP

CCE 的 ELB 集成没有接受这些注解。检查：

```bash
kubectl -n litellm describe svc litellm
kubectl -n litellm get events --sort-by=.lastTimestamp | tail -20
```

把 `scripts/deploy-app.sh` 中的注解块与你所用 CCE 版本的文档对照。关键的四个是 `kubernetes.io/elb.id`、`kubernetes.io/elb.class`、`kubernetes.io/elb.protocol-port` 和 `kubernetes.io/elb.cert-id`。

### ELB 返回 502 / 504

1. `kubectl -n litellm get pods`：三个 Pod 都 Ready 了吗？
2. `kubectl -n litellm port-forward svc/litellm 4000:4000`，然后在本地 curl `/health/readiness`。如果正常，问题在 ELB 与节点之间（安全组或节点端口），不在 LiteLLM。
3. 在控制台查看 ELB 后端健康状态：全部后端不健康说明健康检查路径或端口不对。

### `ImagePullBackOff`

中国区域通常访问不到 `ghcr.io`。把镜像同步过来：

```bash
SWR_REGION=cn-north-4 SWR_ORG=my-org ./scripts/mirror-image.sh 1.106.3
```

并把 `litellm_image_repository` 设为 SWR 路径。同时检查 CCE 节点池能否解析并访问 SWR（同区域走内网，不需要 NAT 网关）。

### 迁移 Job 失败

```bash
kubectl -n litellm get jobs
kubectl -n litellm logs job/litellm-migrate-1
```

| 日志内容 | 原因 |
|---|---|
| `Can't reach database server` | `DATABASE_URL` 错误、RDS 安全组问题，或数据库正在主备切换 |
| `password authentication failed` | Secret 与 RDS 不同步 |
| `P1001` / 超时 | 子网路由或安全组挡住了 5432 |
| 索引构建超时 | `LiteLLM_SpendLogs` 过大；调大 `migration.activeDeadlineSeconds` |

修复后重新执行：

```bash
./scripts/migrate.sh
```

hook 成功之前发布会一直阻塞；旧 Pod 继续提供服务。

### Pod `CrashLoopBackOff` 且 `OOMKilled`

LiteLLM 的 Prisma 查询引擎会保持内存高水位。chart 给每个 Pod 4 GiB，这是文档规定的下限。如果启用了 `store_prompts_in_spend_logs`，应调高上限而不是调低。

### Readiness 503，`db: disconnected`

- RDS 主备切换进行中：等控制台报告新的主实例。
- 安全组被改过：5432 必须对 Pod/节点网段开放。
- 连接数到顶：Pod 日志里有 `too many clients already`。调低 `database_connection_pool_limit` 或扩容 RDS。

### `/v1/models` 返回 `401`

该端点需要主密钥：

```bash
curl -H "Authorization: Bearer $LITELLM_MASTER_KEY" http://<elb-private-ip>/v1/models
```

如果密钥轮换过，更新 Secret 并重启 Deployment。

### 本应放行的网络连接挂起或被拒绝

白名单是 **ELB 监听器的访问控制**，不是安全组，也不是子网 ACL。检查注解是否到达了对象上：

```bash
kubectl -n litellm get ingress litellm -o jsonpath='{.metadata.annotations.kubernetes\.io/elb\.acl-id}'
```

- 为空：`client_cidrs` 没有到达 Ingress；重新执行 `deploy-app`，并确认 `terraform output client_acl_id` 非空；
- 非空但客户端仍被挡：客户端网段不在 IP 地址组里。更新 `client_cidrs` 后重新 apply；地址组由它渲染，不要手工编辑。

网段填错表现为超时，因为监听器在网关看到数据包之前就丢弃了它，不会有 403 可供检索。

### 启用 TLS 后 Redis 报错

`dcs_ssl_enable = true` 要求缓存配置也使用 TLS：当 `REDIS_SSL=true` 时，chart 渲染带 TLS 的 `litellm_settings.cache_params`，而 Secret 已经从 Terraform 输出中带上了该变量。Redis 错误持续时，确认 Pod 确实收到了变量：

```bash
kubectl -n litellm exec deploy/litellm -- printenv REDIS_SSL
```

TLS 由 Terraform 变量 `dcs_ssl_enable` 控制（默认 `false`）；DCS 实例与 `REDIS_SSL` 必须一致，否则会出现 `redis: disconnected`。

### Provider 凭据失效

有人改了 `LITELLM_SALT_KEY`。它用于加密数据库中的 provider 凭据，唯一的修复办法是恢复原值。如果原值丢失，在 Admin UI 中重新录入所有 provider 凭据。

### 所有副本都不可用

每个 Pod 的 readiness 都失败，或者一个 Pod 都没有。按以下顺序检查，每一步排除一层：

```bash
kubectl -n litellm get pods -o wide          # are pods even scheduled?
kubectl -n litellm describe pod <pod>        # Events: ImagePull, probes, OOM
kubectl -n litellm logs deploy/litellm --previous --tail=80
```

| 现象 | 原因 | 处理 |
|---|---|---|
| `0/3 nodes available` | 节点已满或 NotReady | `kubectl get nodes`，检查工作节点状态和磁盘 |
| `CreateContainerConfigError` | 引用的 Secret 缺失或缺少键 | 用 `deploy-app.sh` 重新创建 Secret |
| `ImagePullBackOff` | 镜像未同步 / 拉取密钥错误 | 见上文 ImagePullBackOff 一节 |
| 启动即退出并报 Pydantic 错误 | 渲染出的配置对当前 LiteLLM 版本无效 | 检查迁移 Job 日志；通过 preflight 重新渲染 |

配置无法解析时 LiteLLM 拒绝启动，所以配置错误看起来和崩溃循环一模一样。动手改部署之前，一定先读 `--previous` 日志。

### 请求很慢

改任何东西之前，先把 provider 延迟和网关饱和区分开：

```bash
kubectl -n litellm port-forward deploy/litellm 4001:4001 &
curl -s localhost:4001/metrics/ | grep -E 'remaining_requests|latency_metric_count'
```

- `litellm_remaining_requests_metric` 为 0 或接近 0 → **饱和**。请求排在 `max_parallel_requests` 后面。增加副本（`kubectl -n litellm scale deploy/litellm --replicas=4`），或在 `deploy-inputs.yaml` 中调高单 worker 上限。
- 剩余槽位正常但 P95 高 → **provider**。查看同一时段 fallback 比例是否上升。长上下文提示词流式输出数千 token，耗时几分钟是正常的；在归咎网关之前，先对照模型自身的指标。
- 两项都正常但调用方仍抱怨 → 在 LTS 中看单个请求的 `latency`；一个病态提示词可以拉高平均值而不影响 P95。

### Fallback 正在触发

`litellm_fallback_responses_metric` 速率非零，说明主模型在失败、流量由备用模型承接。网关仍然正常，这条告警说的是模型后端，不是 Pod。

```bash
curl -s http://<elb-private-ip>/v1/models -H "Authorization: Bearer $MASTER" | jq
kubectl -n litellm logs deploy/litellm --tail=200 | grep -i 'fallback\|cooldown'
```

查找点名主模型的 `cooldown` 记录：某个模型失败 `allowed_fails` 次后进入冷却，在 `cooldown_time` 内被跳过。修复 provider（配额、密钥、从 app 子网到端点的可达性），然后等冷却结束。**不要**为了让告警安静而关掉 fallback。

### 数据库连接过多

每个 Pod 打开一个大小为 `database_connection_pool_limit` 的连接池。3 个副本各 10 个连接再加迁移 Job，远低于默认的 `max_connections`，但扩容或 HPA 突增可能超过它。

```bash
# on RDS: current usage
psql -h <rds> -U litellm -d litellm -c \
  "select count(*), state from pg_stat_activity group by state;"
```

要么在 `deploy-inputs.yaml` 中调低 `database_connection_pool_limit` 并重新部署，要么调高 RDS 参数组的 `max_connections` 并重启实例。优先调低连接池：网关的请求少而长，不是多而短，不需要大连接池。

## Gateway 模式（Envoy Gateway）

下面是第一次 Gateway 模式运行中实际遇到的故障，每一个都有具体原因，没有一个是泛泛的“网络问题”。

### `admission webhook ... denied the request: ServiceAccount/Service/Deployment already exists`

Envoy Gateway 插件**按 Gateway 对象名**命名其数据面的 Service 和 Deployment。如果 Gateway 叫 `litellm`，同命名空间里的 LiteLLM 工作负载也叫 `litellm`，webhook 会拒绝创建。chart 把 Gateway 命名为 `<release>-gateway`；不要设置会让两者重名的 `fullnameOverride`。安装失败后，Helm 没有 release，但应用资源还在，下一次安装同样会报 "already exists"：

```bash
kubectl delete namespace litellm          # no release to keep; safe for a test
./scripts/deploy.sh --remote deploy-app
```

### Envoy Pod 拉取 `docker.io/envoyproxy/envoy` 时 `ImagePullBackOff`

Envoy Gateway 上游默认镜像在 Docker Hub 上，而节点没有公网出口。插件自带镜像 `swr.<region>.myhuaweicloud.com/hwofficial/envoy:<tag>`，Terraform 以 `gateway_envoy_image` 输出。chart 把它写进 `EnvoyProxy`（`envoyDeployment.container.image`）。CCE 的分支版本接受**字符串** `repository:tag`，而不是上游的 `repository`/`tag` 对象。`gateway-apply.sh` 现在会在等待十分钟之前先检查这一项。

### Gateway 一直 `Programmed=False`、`AddressNotAssigned`

先 `kubectl -n litellm get pods`：如果 Envoy 数据面 Pod 不是 Ready，先修镜像，再看 ELB。如果 Pod 已 Ready，检查 `EnvoyProxy` 注解：ELB 由 `kubernetes.io/elb.envoy.autocreate` 创建，其值是 `{ "kubernetes.io/elb.class": ..., "kubernetes.io/elb.autocreate": "<json>" }`。内层 JSON 必须是 `"type": "inner"`，`vip_subnet_cidr_id` 使用 access 子网，`elb_virsubnet_ids` 使用 app 子网，且不带 EIP。同时检查该区域的 ELB 配额和 `kubectl -n litellm describe gateway litellm-gateway`。

### 找不到 GatewayClass `envoy-gateway`

`elb_mode = gateway` 时由 Terraform 安装插件（`huaweicloud_cce_addon.envoy_gateway`）；如果这个 class 不存在，说明插件资源创建失败或在 Terraform 之外被删除。执行 `terraform -chdir=terraform/examples/cce-ha state show huaweicloud_cce_addon.envoy_gateway[0]` 检查，并重新运行 `apply-infra`。

### 响应头仍然从 Gateway 泄露

`EnvoyExtensionPolicy` 只在 Envoy Gateway 数据面上运行。确认策略指向实际的 Gateway 名称（`<release>-gateway`）、状态为已接受，并且请求走的是 ELB 私网 IP，而不是直连 LiteLLM Service。

### Envoy 的 ELB Service 被拒绝：`l4_flavor_name/l4_flavor_id must be specified`

Envoy 数据面是 **TCP LoadBalancer Service**，不是 Ingress。CCE 会校验它的 L4 规格，所以 `EnvoyProxy` 注解必须带 `l4_flavor_name`，而不是 `l7_flavor_name`。该故障在 Envoy Gateway 控制器日志中可见（同时表现为 `Programmed=False`）：

```text
admission webhook "validate.crd.service" denied the request:
elb V3 l4_flavor_name/l4_flavor_id field must be specified
```

使用弹性 L4 规格：

```json
"l4_flavor_name": "L4_flavor.elb.pro.max"
```

Terraform 以 `gateway_elb.l4_flavor_name`（变量 `elb_l4_flavor_name`）暴露它。固定规格 `L4_flavor.elb.s1.small` 也能通过校验，但按固定容量计费；这里默认用弹性规格。

### `EnvoyExtensionPolicy` 为 `Invalid`：`attempt to call a non-function object`

Envoy 的 Lua header map 支持 `pairs(headers)`，但**不支持**把 `forEach()` 或 `size()` 当函数调用。用了任意一个的策略都会校验失败：

```text
Lua: validation failed ... attempt to call a non-function object
```

Envoy Gateway 把策略错误视为该路由的致命错误，并装上一个 500 直接响应，所以症状是“ELB 正常，每个 API 调用都返回 500”。遍历要写成：

```lua
for key, _ in pairs(headers) do
  -- ...
end
```

不要用 `getAtIndex()` 做计数循环：越界调用可能一直空转到 5 秒的校验超时。

### LiteLLM CrashLoop：`ValueError: Item '<model>' is not a dictionary`

LiteLLM 的 `router_settings.fallbacks` 是一个**由单键字典组成的列表**：

```yaml
fallbacks:
  - "mock-alpha":
      - "mock-beta"
  - "mock-beta":
      - "mock-alpha"
```

写成普通映射（`"mock-alpha": ["mock-beta"]`）会让 LiteLLM 把键当字符串遍历，启动时崩溃。要检查渲染出的 ConfigMap，而不只是 `values.yaml`；是 chart 模板生成了错误的结构。

### LiteLLM CrashLoop：Redis `127.0.0.1:6379` 连接被拒绝

chart 过去在 Deployment 的显式 `env` 中设置 `REDIS_HOST`、`REDIS_PORT` 和 `REDIS_SSL`。显式 env 优先于 `envFrom`，因此覆盖了 `litellm-secrets` 中的真实值，LiteLLM 去连 localhost。没有模型时这只打印告警；一旦模型缓存初始化，启动就失败，Pod 以 3 退出。

现在 `REDIS_*` 只来自 `existingSecret`。检查是否还有旧的覆盖：

```bash
kubectl -n litellm get deploy litellm \
  -o jsonpath='{.spec.template.spec.containers[0].env}'
```

如果仍包含 `REDIS_HOST=127.0.0.1`，说明 release 运行的是旧 chart，需要升级。

### 等待 KMS 密钥时报 `unexpected state '4'`

此前的 `terraform destroy` 只是把 KMS 密钥排入删除计划（7 天窗口），并没有立即释放别名。用相同 `project_name` 重建时会复用该别名，provider 等待状态 `2`/`5`，而密钥处于状态 `4`（待删除）：

```text
error waiting for KMS key (...) to become ready:
unexpected state '4', wanted target '2, 5'
```

密钥别名现在以两位随机后缀结尾（`random_integer.kms_suffix`），重建的测试环境会使用全新别名。不要对密钥做 `state rm`，也不用等七天。

### Helm release 卡在 `pending-upgrade`

新 Pod 一直不 Ready 时，`helm upgrade --install --wait` 会把 release 留在 `pending-upgrade`。下一次升级就会报 `another operation (install/upgrade/rollback) is in progress`。

```bash
helm -n litellm history litellm
helm -n litellm rollback litellm <last-deployed-revision>
```

修好 chart/配置后再执行升级。除非你打算丢弃数据库支撑的状态，否则不要删除命名空间。

## 销毁测试环境

`terraform destroy` 有两道有意设置的保护，还有两种平台状态会让它中途停下。这四种都在预期之内，都不代表 state 文件损坏。

### `random_password.salt_key has lifecycle.prevent_destroy set`

这道保护是为了让重新 apply 永远不会轮换 `LITELLM_SALT_KEY`（那会让所有已存储的 provider 凭据无法读取）。完整拆除时必须有意解除它：

```bash
# flip to false, destroy, flip back and commit - never leave it false
terraform -chdir=terraform/examples/cce-ha destroy -refresh=false
```

### `Instance cannot be destroyed` / `DBS.301139 The instance is stopped`

RDS 在停止状态下拒绝删除（"Reboot it before deleting it"），而对已停止实例的重启本身也可能以 `DBS.200452 Another operation is being performed ... or the DB instance is faulty` 被拒绝。先在控制台启动它，再重新 destroy。在已停止的实例里删除数据库资源会挂起十分钟然后失败，所以实例变为 ACTIVE 之前不要开始 destroy。

### `CCE.01403001 It's forbidden to delete hosts on current cluster status`

休眠中的集群拒绝删除节点（状态 `Hibernation`）。在控制台唤醒，等到 `Available`，再重新 destroy。此状态下 Kubernetes API 调用也会以 `dial tcp <api>:5443: i/o timeout` 失败，看起来像网络故障，其实不是。

### 能避开大部分麻烦的顺序

1. `kubectl delete ns litellm`（ingress 模式下正是这一步删除 ELB 及其 ENI，避免残留 ENI 占着 VPC）；
2. 销毁 CCE，再销毁 RDS（必须是 ACTIVE），最后是网络层；
3. 确认没有仍处于分配状态的 EIP：遗留的 EIP 会悄悄持续计费。

## 堡垒机访问

### 密钥已注册却报 `Permission denied (publickey)`

`ssh(1)` 读取身份文件旁边的 `<key>.pub` 来决定提供哪个公钥。如果这个 `.pub` 过期了（私钥重新生成过而 `.pub` 没有），ssh 就会提供一个服务器从未收到过的公钥，即使私钥本身完全有效，每次登录也都失败。

```bash
ssh-keygen -y -f $LITELLM_DEPLOY_HOME/state/bastion_key > $LITELLM_DEPLOY_HOME/state/bastion_key.pub   # rewrite the .pub
ssh -vv -i $LITELLM_DEPLOY_HOME/state/bastion_key root@<bastion> 2>&1 | grep Offering   # shows which key is offered
```

`./scripts/deploy.sh bastion-key` 因此会同时重写两半。

### 给运行中的堡垒机绑定密钥对没有任何效果

ECS 的密钥对绑定调用返回成功，但客户机永远拿不到密钥：密钥对只在首次启动时应用。修改 `bastion_public_key` 后必须替换实例：

```bash
terraform -chdir=terraform/examples/cce-ha apply \
  -replace='module.bastion[0].huaweicloud_compute_instance.bastion'
```

bootstrap 模板还会把同一公钥写入 `/root/.ssh/authorized_keys` 并创建 `opt` 账号（免密 sudo），因此即使平台的密钥对注入没有到达客户机，新实例也能登录。

### root 和指定账号都报 `permission denied`

先查源地址：出口 IP 随目的地变化的笔记本（运营商或企业 NAT 池）会用一个不在 `bastion_ssh_cidrs` 中的地址发起连接，此时的故障是连接超时，而不是拒绝。

```bash
curl -s https://ipinfo.io/ip; curl -s https://ifconfig.me/ip   # may differ
```

## Ingress 和 CCE 创建的 ELB

### Ingress 没有 ADDRESS，事件中显示 `ELB.8904`

```
Create ELB(ingress: litellm) error: status_code: 404,
resp_body: {"error_msg":"get network or subnet info by elb_virsubnet_ids failed","error_code":"ELB.8904"}
```

`kubernetes.io/elb.autocreate` 中的两个子网字段接受**不同类型的 ID**，混用正好会产生这个 404：

| 字段 | 接受 | 来源 |
|---|---|---|
| `vip_subnet_cidr_id` | Neutron **子网** ID | `module.network.access_subnet_neutron_id`（`ipv4_subnet_id`） |
| `elb_virsubnet_ids` | VPC **网络** ID（列表） | `module.network.access_subnet_id`（`huaweicloud_vpc_subnet.this.id`） |

已直接对 ELB v3 API 验证：`vip_subnet_cidr_id=<subnet id>` + `elb_virsubnet_ids=[<network id>]` 能创建内网 ELB；其他组合一律返回 404。两个字段都属于 **access** 子网：ELB 私网 IP 位于入口子网，在 app 子网前面。

另外注意 `kubernetes.io/elb.autocreate` 是**不可变**的：修改它必须删除并重建 Ingress，否则 helm 的 patch 会被拒绝，旧的 ELB 配置悄悄保留。

### ELB 私网 IP 有响应，但每个请求都超时

1. 检查监听端口与协议是否匹配。`tls_mode = none` 时监听器必须是 HTTP:80；监听在 443 的 HTTP 监听器，任何探测 80 的客户端（包括 `scripts/smoke-test.sh`）都访问不到。
2. 检查 ELB 后端服务器组是否有成员。在 overlay（`overlay_l2`）集群上，Service 必须是 **NodePort**：CCE 把 `node:nodePort` 注册为后端成员。ClusterIP Service 会让后端组为空，ELB 私网 IP 接受连接后随即断开。

```bash
kubectl -n litellm get ingress litellm -o jsonpath='{.metadata.annotations}'
kubectl -n litellm get svc litellm -o jsonpath='{.spec.type}'
```

### `deploy-app` 一直部署旧配置

堡垒机上的 bundle 是渲染结果的缓存。`scripts/remote-deploy.sh` 正是为此在每次 `deploy-app`/`verify` 时重新渲染并上传：“存在”检查不等于“新鲜”检查，过期的 `values.yaml` 会悄悄部署昨天的注解（这曾让 ELB 子网 ID 问题多花了两轮排查）。

## 可观测性

### LTS 中没有日志

- `terraform output lts_log_group_id` 必须非 null。
- ELB 日志关联要求负载均衡先存在；如果 apply 在 ELB 就绪前创建了关联，重新 apply。
- 检查 LTS 日志流名称：`<prefix>-elb-access`。

### 告警从不触发

告警需要显式启用，SMN 订阅还必须通过邮件确认。先在 CES 控制台核对你所在区域的指标名和维度：指标写错时资源能创建出来，但永远不会触发。

## 寻求帮助

提交 issue 时附上：`terraform version`、provider 版本、区域、出错的资源，以及相关日志片段（隐去密钥）。
