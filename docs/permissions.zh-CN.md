> [English](permissions.md) | **中文**

# 权限

部署需要什么权限、谁需要、为什么需要。内容从本仓库实际创建的资源推导：下面的表格是逐一列举 `terraform/` 下每个 `resource`/`data` 块得到的，没有任何猜测项。

华为云通过 **IAM 角色**（粗粒度，按服务）或**策略**（细粒度）授权。部署用角色就够；策略面向必须最小化影响面的团队。两者都覆盖。

## 三类主体，三套不同权限

不要把三套权限给同一个身份。拆分的全部意义在于：长期运行的运行时完全没有云 API 权限。

| 主体 | 运行位置 | 需要 | 不得拥有 |
|---|---|---|---|
| **部署操作者** | 你自己的机器（或 CI） | 创建 / 删除下述基础设施 | CI 中的 `kubectl` cluster-admin、运行时机密 |
| **堡垒机操作者** | VPC 内的堡垒机 | 集群上的 `kubectl` + `helm`、SSH | 任何云 API 写权限 |
| **运行时（Pod）** | CCE 工作节点 | 不需要任何 IAM 权限 | 委托（agency），见下文 |

网关用 Kubernetes Secret 中的密码向 PostgreSQL 和 Redis 认证。它从不调用云 API，所以节点上不挂委托，被攻陷的 Pod 无法横向进入你的云账号。

## 部署操作者：按服务划分的角色

把角色授给一个**用户组**，再把操作者的 IAM 用户放进该组。下面每个角色都是华为云内置系统角色。

| 角色 | 覆盖范围（本仓库创建的资源类型） | 使用阶段 |
|---|---|---|
| `VPC Administrator` | `huaweicloud_vpc`、`huaweicloud_vpc_subnet`、`huaweicloud_networking_secgroup`、`huaweicloud_networking_secgroup_rule`、`huaweicloud_vpc_eip`、`huaweicloud_compute_eip_associate`、`huaweicloud_vpcep_endpoint` | plan（数据源）、apply |
| `NAT Administrator` | `huaweicloud_nat_gateway`、`huaweicloud_nat_snat_rule` | apply |
| `CCE Administrator` | `huaweicloud_cce_cluster`、`huaweicloud_cce_node` | apply |
| `ECS Administrator` | `huaweicloud_compute_instance`（堡垒机）、`huaweicloud_availability_zones`、`huaweicloud_images_image` | plan、apply |
| `ELB Administrator` | `huaweicloud_elb_loadbalancer`、`huaweicloud_elb_certificate`、`huaweicloud_elb_log`、`huaweicloud_elb_flavors` | plan、apply |
| `RDS Administrator` | `huaweicloud_rds_instance`、`huaweicloud_rds_pg_database` | apply |
| `DCS Administrator` | `huaweicloud_dcs_instance`、`huaweicloud_dcs_flavors` | plan、apply |
| `KMS Administrator` | `huaweicloud_kms_key`、`huaweicloud_csms_secret` | apply |
| `LTS Administrator` | `huaweicloud_lts_group`、`huaweicloud_lts_stream`、`huaweicloud_lts_host_group`、`huaweicloud_lts_cce_access` | apply |
| `AOM Administrator` | `huaweicloud_aom_prom_instance` | apply |
| `CES Administrator` | `huaweicloud_ces_alarmrule` | apply |
| `SMN Administrator` | `huaweicloud_smn_topic`、`huaweicloud_smn_subscription` | apply |
| `VPN Administrator` | `huaweicloud_vpn_gateway`、`huaweicloud_vpn_customer_gateway` | 仅当 `vpn_enabled=true` |
| `SWR Administrator` | 镜像同步（`scripts/mirror-image.sh`） | 仅当需要同步镜像 |
| `Tenant Administrator` | 创建 CCE 委托 | 仅首次创建集群时 |

`preflight` 和 `plan` 用只读角色就够。`apply` 需要写角色。如果你的流程由另一个身份评审 plan，该身份只需要对应的 `* ReadOnlyAccess` 角色加上上面两个数据源。

### 唯一一个不明显的要求：CCE 委托

创建 CCE 集群会让 CCE 代表你执行操作（挂载 EVS 卷、纳管节点、绑定 ELB）。华为云用**委托**（agency）来表达这一点。在项目中创建第一个集群时，平台需要创建该委托，这要求 `iam:agencies:create`，它由 `Tenant Administrator` 持有，而不是 `CCE Administrator`。

两种处理方式：

1. **仅在首次 apply 时**给部署身份授予 `Tenant Administrator`，之后移除。最简单，多数团队这么做。
2. 由管理员事先创建委托，部署身份只给 `CCE Administrator`。请对方创建一个授权给 CCE、名为 `cce_admin_trust` 的委托。

如果 `apply` 在创建集群时因委托或 `iam:agencies` 报错，原因就在这里，不是 Terraform 的缺陷。

### 策略名称：`*FullPolicy` 与旧的角色叫法

华为云重命名过系统权限。当前的 IAM 策略名为 `<Service>FullPolicy` / `<Service>ReadOnlyPolicy`：官方 CCE Terraform 最佳实践给操作者组点名了 `CCEFullPolicy` 和 `CCEReadOnlyPolicy`，给创建用户和授权的身份点名了 `IAMFullPolicy`。网关和控制台对同样的授权仍显示旧的角色叫法（`CCE Administrator`、`VPC Administrator`、`Tenant Administrator`），所以本文中两种名称指同一样东西：以你的控制台列出的为准，不要假定一个那里没显示的名称。

要获取你账号中的准确显示名称：打开 **IAM → 权限 → 策略**，按服务过滤，把名称抄进你自己部署用的 `docs/permissions.md`。

### 工作节点磁盘加密要求委托有 KMS 权限

`encrypt_node_volumes = true` 让 CCE 用项目密钥加密 EVS 卷。CCE 是**以集群委托的身份**发起该调用，而不是用你的 AK/SK，所以委托必须能使用该密钥。否则节点创建失败并报：

```
CCE_CM.0004 Request is invalid
Invalid cmkid, err: ... check-cmk-permission-via-agency ...
{"message":"get Agency's token failed.","code":"EVS.2264"}
```

这种情况下密钥是有效的，问题在委托。要么给 `cce_admin_trust` 授予 KMS 访问权限，要么保持 `encrypt_node_volumes = false`（默认），依靠平台默认的 EVS 加密。

## 用最小自定义策略替代宽泛角色

对无法授予全服务管理员角色的团队，下面这个策略恰好覆盖本仓库用到的操作：

```json
{
  "Version": "1.1",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "vpc:vpcs:*", "vpc:subnets:*", "vpc:securityGroups:*",
        "vpc:publicIps:*", "vpc:bandwidths:*", "vpc:ports:*",
        "vpc:vpcs:list", "vpc:subnets:list", "vpc:securityGroups:list",
        "vpcep:endpoints:*",
        "nat:natGateways:*", "nat:snatRules:*",
        "cce:cluster:*", "cce:node:*",
        "ecs:cloudServers:*", "ecs:flavors:get", "ecs:serverKeypairs:*",
        "ims:images:list",
        "elb:loadbalancers:*", "elb:certificates:*", "elb:logtanks:*",
        "elb:flavors:get",
        "rds:instance:*", "rds:database:*", "rds:flavors:list",
        "dcs:instance:*", "dcs:flavors:list",
        "kms:cmk:*", "kms:dek:*", "csms:secret:*",
        "lts:groups:*", "lts:streams:*", "lts:topics:*",
        "aom:*:get*", "aom:*:list*", "aom:prometheus:*",
        "ces:alarms:*",
        "smn:topic:*",
        "iam:agencies:create", "iam:agencies:list",
        "iam:permissions:grantRoleToAgency"
      ]
    }
  ]
}
```

不使用相应路径时删掉 `vpn:*` 和 `swr:*`。写操作不要给运行时身份和堡垒机身份。

## 堡垒机操作者需要什么

不需要任何 IAM 权限。堡垒机获得：

- `deploy.sh deploy-app` 写出的 kubeconfig（0600，在操作者 home 目录下），或由 CCE 单独签发给它的 kubeconfig；
- 已安装的 `kubectl` 和 `helm`；
- 到集群 API（`6443`）的网络可达性，ops 子网安全组已经放行。

**不要**为堡垒机生成 cluster-admin 的 kubeconfig 并在部署后留在上面。签发、使用、吊销。CCE 允许把 kubeconfig 绑定到 IAM 用户，这比共享的 cluster-admin 文件更好。

## 审计人员与只读访问

把上面每个角色对应的只读版本（`VPC ReadOnlyAccess`、`CCE ReadOnlyAccess`、`RDS ReadOnlyAccess` 等）授给审计组。`scripts/preflight.py` 中的每项检查和 `verify` 检查的所有内容都是只读的，因此审计人员无需任何写权限即可复现部署后验证。

## 部署前检查某个身份

`preflight` 只报告凭据是否存在，不会枚举每个 API 权限，那需要每个服务调用一次。要确认某个身份能胜任，让它去读部署会涉及的服务：

```bash
./scripts/check-permissions.sh          # read-only probe, prints a matrix
```

这里报 `403` 的项会在 `apply` 时失败，而不是在 `plan` 时，所以要在首次 apply 之前运行，而不是过程中。
