> [English](security.md) | **中文**

# 安全

## 一段话说明威胁模型

网关持有模型 provider 的凭据，并签发带预算的虚拟 Key。真正重要的资产是两项：provider 密钥（存在 PostgreSQL 中，用盐密钥加密）和主密钥（管理员权限）。其他一切（Pod、节点、负载均衡）都可以替换。下面的控制措施聚焦于让这两项资产不进入日志、git、Helm values 和未认证的网络路径。

## 密钥生命周期

| 密钥 | 生成方 | 存储位置 | 谁能接触 |
|---|---|---|---|
| `LITELLM_MASTER_KEY` | `random_password`，48 字符，`sk-` 前缀 | CSMS、Terraform state、Kubernetes Secret | 管理员 |
| `LITELLM_SALT_KEY` | `random_password`，48 字符 | CSMS、Terraform state、Kubernetes Secret | 仅 Pod |
| RDS 密码 | `random_password`，24 字符 | CSMS、Terraform state、Kubernetes Secret | 仅 Pod |
| Redis 密码 | `random_password`，24 字符 | CSMS、Terraform state、Kubernetes Secret | 仅 Pod |
| Provider 密钥 | 你 | `$LITELLM_DEPLOY_HOME/secrets/app.env`（已 gitignore）→ Kubernetes Secret | 仅 Pod |

代码强制执行的规则：

- **没有 AK/SK 变量。** provider 从环境变量读取；不存在可能被误提交的 `access_key` 输入。
- **`LITELLM_SALT_KEY` 带 `prevent_destroy`。** Terraform 拒绝重新生成它。丢失它意味着要重新录入所有 provider 凭据。
- **Helm values 从不包含机密。** chart 要求提供 `existingSecret`，缺少时渲染失败。
- **`.gitignore` 屏蔽** `*.tfvars`、`*.auto.tfvars`、`*.pem`、`*.key`、`secrets.yaml`、`.env` 和 kubeconfig。

## 谁可以调用网关

主密钥是管理员凭据：它可以创建密钥、读取用量日志、列出所有模型。绝不要把它交给调用方应用。初始化分两步：

```bash
# 1. Ops does this once, from the bastion, with the master key
MASTER=$(terraform -chdir=terraform/examples/cce-ha output -json app_env | jq -r .LITELLM_MASTER_KEY)

curl -s "http://<elb-private-ip>/key/generate" \
  -H "Authorization: Bearer $MASTER" \
  -H 'Content-Type: application/json' \
  -d '{"key_alias":"app-prod","models":["glm-5.3","deepseek-v4.1-flash"],
       "metadata":{"owner":"<team>"}}' | jq -r .key

# 2. Give that sk-... to the application, and only that
```

每个调用方应用一个 Key，`models` 收窄到该应用实际需要的范围。某个 Key 泄露时，吊销这一个即可，不必轮换主密钥并重新部署所有调用方。

本方案不使用 LiteLLM 的预算和限流功能。Key 用于按模型授权，不用于计费。即便如此也要把 `models` 收紧：它是阻止一个团队消耗另一个团队模型配额的唯一手段。

Provider 凭据用 `LITELLM_SALT_KEY` 加密。轮换盐密钥会让所有已存储的 provider 密钥无法读取，所以它带 `prevent_destroy`，并且应和数据库一起写进备份手册。

Terraform state 中仍然包含生成的密码。要把它当机密对待：私有 OBS 桶、服务端加密、受限的 IAM，state 文件在笔记本上停留的时间不超过必要。

## 网络

| 控制项 | 默认值 |
|---|---|
| RDS/DCS 暴露面 | data 子网，无 EIP，安全组只接受来自 app 和 ops 子网的 5432/6379 |
| 网关入口（Ingress 模式） | 内网 ELB，无 EIP；由 ELB 监听器白名单（`client_cidrs` + `admin_cidrs` + ops 子网组成的 VPC IP 地址组）决定谁可以调用 `/v1/*` |
| 网关入口（Gateway 模式） | 由 Envoy Gateway 插件创建的内网 ELB；**没有监听器 ACL**，来源限制在 VPC 级。默认 HTTP/80，配 CSMS 证书走 HTTPS/443 |
| 管理面 | LiteLLM Key 的权限范围；Ingress 模式下网络白名单与 API 客户端共用，因为两者使用同一个 443 监听器。Gateway 模式没有可共用的监听器 ACL |
| SSH | 只能到堡垒机，且只允许来自 `bastion_ssh_cidrs` |
| 公网暴露面 | 仅一个：堡垒机 EIP |
| Pod 出网 | NAT 网关（仅当模型端点需要公网时）；Pod 从不分配公网 IP |
| TLS | Ingress 模式：`enable_https` 搭配 ELB 证书；关闭它只是实验开关。Gateway 模式：默认 HTTP 80；当 `gateway_tls_csms_secret_name` 指向一个 CSMS 证书时用 HTTPS 443 |
| 可信代理 | `trusted_proxy_ranges` 渲染为与 VPC 网段一致 |

在 **Ingress 模式**下，白名单作用在**监听器**上，而不是子网上，也不是用安全组实现。华为云文档说明，负载均衡的私网 IP 不受其所在子网网络 ACL 过滤，所以写在那里的规则永远匹配不到；CCE 根据 `kubernetes.io/elb.acl-*` 注解渲染监听器访问控制，背后是一个 VPC IP 地址组（`terraform output client_acl_id`）。`client_cidrs`、`admin_cidrs` 和 ops 子网合并成一个组，因为它们共用 443 监听器；更窄的管理员权限来自 LiteLLM Key 的权限范围，而不是网络。

在 **Gateway 模式**下，Envoy 创建的 ELB 没有监听器 ACL。因此 `client_cidrs` 和 `admin_cidrs` 不会在负载均衡上生效，访问控制依靠 VPC 路由和安全组边界。不要把该模式说成 Ingress 模式在 ACL 上的等价替代。

ELB 是**内网**的。互联网到网关没有任何路径，所以 `client_cidrs`/`admin_cidrs` 必须是私网段：公网段永远匹配不到真实源地址。如果调用方在别处，应打通那个网络（VPN 或对等连接），而不是把 ELB 暴露出去。

## TLS

- 在 ELB 上用 SCM/ELB 的证书终结 TLS。
- 使用 `tls-1-2-strict` 或自定义安全策略；ELB 默认值（`tls-1-0`）仍允许 TLS 1.0。
- 不要通过明文 HTTP 发送主密钥。实验档位正是这么做的，所以它才被标为仅限实验。

## 镜像供应链

- 固定到精确的 tag（`1.106.3`），绝不用 `latest` 或 `main-stable`。回滚依赖不可变的 tag。
- 同步镜像前先验签：

  ```bash
  cosign verify \
    --key https://raw.githubusercontent.com/BerriAI/litellm/e82a3c646908ba0a6ee0beddc4310d7a6cac4065/cosign.pub \
    ghcr.io/berriai/litellm:1.106.3
  ```

  签名密钥在 1.106.3 版本中更换过；旧提交 `0112e53` 中的密钥已无法通过验证。`cosign.pub` 的预期 SHA-256 为 `e3fe3e08c44b16407fe0b37c43b4f8b603b3a0f4ee74c29e647bc022d762c2c0`。
- 默认镜像以 root 运行。要求更严格时，使用 `litellm-non_root` 镜像，并设置 `runAsNonRoot: true`、`runAsUser: 1000`。
- 同步到 SWR 并在那里扫描；不要因为仓库在内网就运行未经验证的镜像。

## IAM

谁需要哪个角色以及原因，见 **[docs/permissions.zh-CN.md](permissions.zh-CN.md)**。该页根据本仓库实际创建的资源类型整理，按阶段列出角色，而不是给通配权限。

三类主体，有意分开：

- **部署操作者**（你的机器或 CI）持有写权限角色；
- **堡垒机操作者**只有 `kubectl`/`helm`，没有任何云 API 权限；
- **运行时**什么都不持有。Pod 从 Kubernetes Secret 读取数据库和 Redis 密码，节点上不挂任何委托，因此被攻陷的 Pod 无法调用云 API。

唯一一个不明显的依赖：项目里第一个 CCE 集群需要一个**委托**，这要求 `Tenant Administrator`（或预先创建好 `cce_admin_trust`）。只有 `CCE Administrator` 会在这一步失败。

首次 apply 前运行 `./scripts/check-permissions.sh`。它以只读方式探测每个服务，在修复成本最低的时候提前报出 `403`。

运维人员需要控制台只读权限加 `kubectl` 权限。不要把 cluster-admin kubeconfig 放进 CI；部署脚本把它写到操作者 home 目录下一个权限 0600 的文件中。

## 应用加固

- `STORE_MODEL_IN_DB=False` 是有意设置的：模型的权威来源是 git 中的 `models.yaml`，不是数据库。不要打开它。
- Key 只用于按模型授权：本方案不使用 LiteLLM 的预算和限流。每个 Key 的 `models` 列表要收紧，它是阻止一个团队消耗另一个团队模型配额的唯一手段。
- 不需要时不要启用 `store_prompts_in_spend_logs`：提示词是敏感数据，且数据行会很大（LiteLLM 建议预留更多内存）。
- `allow_requests_on_db_unavailable` 有意**不**启用。启用后，数据库故障期间请求会以受限身份放行；这是可用性与安全的取舍，应当由你明确决定。
- 只有接受探测每个模型的 token 成本时，才设置 `background_health_checks`。

## 日志与审计

- ELB 访问日志进入 LTS（`huaweicloud_elb_log`；ingress 模式在执行 `./scripts/deploy.sh elb-logs` 后绑定）。Gateway 模式使用四层 ELB，没有访问日志：Envoy 输出到 stdout 的访问日志就是请求记录。
- 所有命名空间的容器 stdout/stderr 进入 LTS（`huaweicloud_lts_cce_access`）。
- LiteLLM 把用量日志和请求元数据写入 PostgreSQL；表增长较快时要设置保留策略。
- 告警和看板随 `monitoring/` 提供；导入它们而不是自己另写，这样指标改名时只需改一个文件，而不是 N 个控制台。
- 有管理员离职时轮换主密钥；Admin UI 前面没有按管理员区分的身份认证。

## 上线前检查清单

完整的逐项清单在 [sa-checklist.md](sa-checklist.md)，包括本文只做概述的网络、出网、数据层和加密门禁。安全相关项在此重复，便于评审：

- [ ] 专用 IAM 用户，账号启用 MFA，不共享 AK/SK
- [ ] state 桶私有且加密，访问有日志
- [ ] TLS 证书有效，仅 TLS 1.2+，`enable_https = true`
- [ ] `client_cidrs` 和 `admin_cidrs` 是私网段，不是 `0.0.0.0/0`
- [ ] `bastion_ssh_cidrs` 只包含运维人员的出口 IP
- [ ] 盐密钥在 Terraform state 之外另有备份
- [ ] 镜像经 cosign 验签并同步到 SWR
- [ ] `$LITELLM_DEPLOY_HOME/secrets/app.env` 已 gitignore，且不在 shell 历史中
- [ ] 已从 `monitoring/` 导入告警规则和看板
- [ ] 已在非生产 RDS 实例上完成恢复演练
