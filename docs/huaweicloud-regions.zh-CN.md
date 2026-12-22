> [English](huaweicloud-regions.md) | **中文**

# 华为云区域、端点和可用区

本仓库使用的参考数据。区域和可用区编码**不能**互换使用：各站点的规格编码、可用区后缀和可用服务都不同。修改 `region` 之前一定要用 API 重新核对。

## 端点规则

```
https://{service}.{region}.myhuaweicloud.com
```

| 服务 | 端点 |
|---|---|
| IAM（全局） | `iam.myhuaweicloud.com` |
| VPC | `vpc.{region}.myhuaweicloud.com` |
| ECS | `ecs.{region}.myhuaweicloud.com` |
| EVS | `evs.{region}.myhuaweicloud.com` |
| IMS | `ims.{region}.myhuaweicloud.com` |
| RDS | `rds.{region}.myhuaweicloud.com` |
| DCS | `dcs.{region}.myhuaweicloud.com` |
| CCE | `cce.{region}.myhuaweicloud.com` |
| ELB | `elb.{region}.myhuaweicloud.com` |
| NAT | `nat.{region}.myhuaweicloud.com` |
| KMS | `kms.{region}.myhuaweicloud.com` |
| CSMS | `csms.{region}.myhuaweicloud.com` |
| LTS | `lts.{region}.myhuaweicloud.com` |
| SMN | `smn.{region}.myhuaweicloud.com` |
| CES | `ces.{region}.myhuaweicloud.com` |
| VPN | `vpn.{region}.myhuaweicloud.com` |
| VPCEP | `vpcep.{region}.myhuaweicloud.com` |
| OBS | `obs.{region}.myhuaweicloud.com` |
| SWR | `swr.{region}.myhuaweicloud.com` |

Terraform provider 从 `region` 推导端点，因此通常不需要逐服务配置端点。

## 中国站

| 区域 | 名称 |
|---|---|
| `cn-north-1` | 华北-北京一 |
| `cn-north-2` | 华北-北京二 |
| `cn-north-4` | 华北-北京四 |
| `cn-north-9` | 华北-乌兰察布一 |
| `cn-east-2` | 华东-上海二 |
| `cn-east-3` | 华东-上海一 |
| `cn-south-1` | 华南-广州 |
| `cn-southwest-2` | 西南-贵阳一 |

## 国际站（常用区域）

| 区域 | 名称 |
|---|---|
| `ap-southeast-1` | 亚太-香港 |
| `ap-southeast-2` | 亚太-曼谷 |
| `ap-southeast-3` | 亚太-新加坡 |
| `ap-southeast-4` | 亚太-雅加达 |
| `eu-west-101` | 欧洲-巴黎 |
| `af-south-1` | 非洲-约翰内斯堡 |
| `me-east-1` | 中东-利雅得 |
| `sa-east-1` | 南美-圣保罗 |

> 中国站支持企业项目，国际站不支持。当 `site_type = "international"` 时，`cce-ha` 示例强制 `enterprise_project_id = "0"`。

## 可用区编码并不规则

可用区后缀**不保证**是 `a/b/c`，也不保证连续。已验证的例子（2026-10）：

| 区域 | 可用区 | 说明 |
|---|---|---|
| `cn-north-4` | `4a`、`4b`、`4c`、`4g` | 跳过 d/e/f |
| `cn-southwest-2` | `2a`、`2d`、`2e`、`2f` | 没有 b/c |
| `me-east-1` | `1a`、`1b`、`1c` | 三个可用区 |
| `ap-southeast-3` | `3a`、`3b`、`3c`、`3e` | 跳过 d |
| `ap-southeast-2` | `2a`、`2b`、`2c` | 三个可用区 |

正因如此，示例从不硬编码可用区名称：

```hcl
data "huaweicloud_availability_zones" "this" {}

locals {
  az_count = min(3, length(data.huaweicloud_availability_zones.this.names))
  azs      = length(var.az_list) > 0 ? var.az_list : slice(data.huaweicloud_availability_zones.this.names, 0, local.az_count)
}
```

只有需要指定某几个可用区时（例如让 RDS 和 ELB 保持在相同的两个可用区），才显式设置 `az_list`。

## 规格编码因区域而异

`terraform/examples/cce-ha/variables.tf` 中的默认值在 `cn-north-4` 验证过：

| 资源 | 编码 |
|---|---|
| CCE 集群 | `cce.s2.small` |
| CCE 节点 | `x1.8u.16g` |
| RDS PostgreSQL | `rds.pg.n1.xlarge.2.ha` |
| DCS Redis | `redis.ha.xu1.large.r2.2` |
| ELB | 弹性 L7（`L7_elastic_max`，自动选择） |

换区域意味着上面每个编码都要重新验证。RDS 和 DCS 模块提供数据源查询作为替代，但为了可复现，优先使用固定编码。

## 快速验证一个区域

```bash
./scripts/creds.sh load    # exports HW_ACCESS_KEY / HW_SECRET_KEY from $LITELLM_DEPLOY_HOME/secrets/hw.env
cat > /tmp/az.tf <<'EOF'
terraform {
  required_providers {
    huaweicloud = { source = "huaweicloud/huaweicloud", version = "~> 1.99" }
  }
}
provider "huaweicloud" { region = "cn-north-4" }
data "huaweicloud_availability_zones" "this" {}
output "azs" { value = data.huaweicloud_availability_zones.this.names }
EOF
terraform -chdir=/tmp init -backend=false && terraform -chdir=/tmp apply -auto-approve
```

不用 Terraform 也能做同样的检查：

```bash
curl -s https://ecs.cn-north-4.myhuaweicloud.com/ | head -c 200
```
