> [English](modelarts-intranet.md) | **中文**

# 通过私有网络调用 ModelArts

默认情况下，网关经 NAT 网关走公网访问模型 API。对于 ModelArts 在线推理，可以用 VPC 终端节点（VPCEP）让流量留在 VPC 内，华为云称之为“内网接入”。

当推理流量不允许经过公网，或者关注时延和出网费用时，这一点很重要。

## 工作原理

```mermaid
flowchart LR
  P["litellm pod<br/>(VPC 10.0.0.0/16)"] --> E["VPCEP ENI<br/>10.0.3.x"]
  E --> S["ModelArts online inference"]
```

终端节点在专用的 VPCE 子网中获得一个私网 IP。网关像调用任何 OpenAI 兼容的 provider 一样调用 `http://<endpoint>/v1/...`，所以 LiteLLM 中除了 `api_base` 什么都不用改。

## 两种创建方式，任选其一

### 方式 A：ModelArts 控制台流程

ModelArts 控制台可以替你创建终端节点：

1. 打开 **模型推理 → 在线推理**，找到服务（状态必须是运行中），复制其服务 ID。
2. 打开 **内网接入管理 → 我的申请 → 创建**。
3. 选择网络类型：
   - **用户网络**：选择你的 VPC 和子网（使用本仓库创建的 VPCE 子网，默认 `10.0.3.0/28`）。
   - **资源池网络**：选择资源池。
4. 可选：添加自定义访问地址。每个接入最多 10 个 URL。
5. 提交后等待状态变为 **接入成功**；复制列表中显示的访问地址。

服务文档中的注意事项：

- 每个推理服务在每个 VPC 只能有一个内网接入；
- 除非服务开启了“免审批”，申请可能需要审批；
- 删除接入会同时删除终端节点。

### 方式 B：由 Terraform 管理终端节点

如果希望终端节点作为整套环境的一部分：

```hcl
vpce_enabled              = true
modelarts_vpce_service_id = "<vpcep service id>"
```

它在 VPCE 子网中创建 `huaweicloud_vpcep_endpoint`，并以 `modelarts_endpoint` 输出私网 IP。

同一服务和 VPC **不要**两种方式都用：控制台流程会创建自己的终端节点，再建第二个会冲突。

## 权限

控制台流程至少需要：

| 操作 | 用途 |
|---|---|
| `modelarts:workspace:get` | 访问工作空间 |
| `modelarts:service:list` | 列出推理服务 |
| `modelarts:pool:list` | 列出资源池 |
| `vpc:vpcs:list`、`vpc:subnets:get` | 选择 VPC/子网 |
| `modelarts:intranetConnection:list/create/update/delete` | 管理接入 |

ModelArts 还需要一个能创建和删除 VPCEP 终端节点的委托（`vpcep:endpoints:create/delete/get/list`）。在 ModelArts → 授权 中配置一次即可。

## 接入 LiteLLM

把访问地址对应的密钥写入 `$LITELLM_DEPLOY_HOME/secrets/app.env`，变量名用你的 `deploy-inputs.yaml` 条目在 `api_key_env` 中引用的名称：

```bash
GLM_API_KEY=<key issued by ModelArts/MaaS>
```

并在 `deploy-inputs.yaml` 中声明模型：

```yaml
models:
  - name: glm-5.3
    model: openai/glm-5.3          # the openai/ prefix selects the OpenAI-compatible path
    api_base: https://<vpce-ip>/v2/
    api_key_env: GLM_API_KEY
    mode: chat
```

`api_base` 指向 VPC 终端节点 IP 时，不需要 NAT 或任何公网出口。

## 从集群内验证

```bash
kubectl -n litellm exec deploy/litellm -- \
  curl -sS http://10.0.3.42/v1/models \
  -H "Authorization: Bearer $GLM_API_KEY"
```

如果卡住，说明从 Pod 子网到终端节点 IP 不通：检查 VPCE 子网路由和终端节点状态。

## 安全组和 DNS

- 终端节点网卡位于 VPCE 子网；Pod 子网必须能路由到它（它在 VPC 内，所以自动满足）。
- 如果启用了私有 DNS（`enable_dns = true`），用私有域名代替 IP；终端节点重建后域名仍然有效。
- 不要把终端节点开放给 `0.0.0.0/0`；VPCEP 白名单是控制谁能使用它的手段。
- 如果网关还要调用公网 provider，保留 NAT 网关；终端节点只覆盖 ModelArts。

## 什么时候改用公网端点

MaaS 通常提供带普通 API Key 认证的公网 HTTPS 端点。它更简单，不需要 VPCEP，代价是走公网出口。当合规、时延或出网费用有要求时，使用私网路径。
