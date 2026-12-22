> [English](verification-report-2026-11-27.md) | **中文**

# Gateway 模式验证报告（2026-11-27）

在 `cn-southwest-2` 一个全新的华为云账号上做的端到端运行，`elb_mode = gateway`（CCE Envoy Gateway 插件），仅 HTTP，模型由本地 mock 提供。目的是证明客户端可见的契约，而不是 provider 质量：

- 没有任何 `x-litellm-*` 响应头到达客户端；
- `x-litellm-call-id` 改名为 `x-hwc-call-id`；
- JSON 和 SSE 都能经内网 ELB 正常工作；
- 错误响应不带任何 LiteLLM 特征。

## 1. 环境

| 项 | 值 |
|---|---|
| 区域 / 可用区 | `cn-southwest-2`，`cn-southwest-2d` + `-2e` |
| 集群 | CCE `v1.36`、`cce.s2.large`、3 × `x1.8u.16g`、`overlay_l2` |
| 数据 | RDS PostgreSQL 16 HA、DCS Redis HA |
| 网关 | CCE 插件 `envoy-gateway` `1.0.52`，镜像 `swr.../hwofficial/envoy:v1.37.3_1.0.52` |
| 入口 | 内网 ELB，私网 IP `10.0.0.188`，80 端口 |
| 应用 | LiteLLM `1.106.3`，3 副本，镜像来自 SWR |
| 模型 | `mock-alpha`、`mock-beta`；一个本地 mock Deployment，回答固定 200 字符 |
| TLS / ACL | TLS 关闭；Gateway 创建的 ELB 没有监听器 ACL（见第 6 节） |

## 2. 结果

四项契约检查全部通过。

| 检查项 | 结果 | 证据 |
|---|---|---|
| Gateway 已接受并完成编程 | PASS | `Programmed=True`，地址 `10.0.0.188` |
| 模型列表 | PASS | `/v1/models` → `mock-alpha`、`mock-beta` |
| 非流式 completion | PASS | HTTP 200，响应体 200 字符，有 `x-hwc-call-id` |
| 流式 completion | PASS | SSE 10 帧，拼接后正文 200 字符 |
| 无 `x-litellm-*` 响应头 | PASS | JSON、SSE、错误和 `/ui/` 响应上均 0 匹配 |
| 错误响应干净 | PASS | HTTP 400，响应体不含 `litellm` 字符串 |
| Readiness | PASS | `{"status":"healthy","db":"connected"}` |
| UI 路由 | PASS | `/ui/` HTTP 200，`text/html`，18,395 字节 |
| 可复现检查 | PASS | `tests/mock-llm/verify.sh` → 4 × PASS |

原始证据在 `.local/verify/`（已 gitignore）：`gateway.txt`、`svc.txt`、`readiness.*`、`models.json`、`chat.*`、`stream.*`、`err.*`、`ui.*`、`verify.out`。

## 3. 证据

Gateway 和 Service：

```text
NAME              CLASS           ADDRESS      PROGRAMMED   AGE
litellm-gateway   envoy-gateway   10.0.0.188   True         72m

NAME              TYPE           CLUSTER-IP      EXTERNAL-IP   PORT(S)
litellm-gateway   LoadBalancer   10.247.241.129  10.0.0.188    80:31311/TCP
```

非流式响应头（唯一的自定义头就是改名后的那个）：

```text
HTTP/1.1 200 OK
x-hwc-call-id: 00000000-0000-4000-8000-000000000000
```

同一请求从集群内直接发给 LiteLLM Service，可以看到过滤器需要去掉什么：21 个 `x-litellm-*` 头，包括原始 call id：

```text
x-litellm-call-id: f4bb4d80-...
x-litellm-model-id: d211efd8...
x-litellm-model-name: openai/mock-alpha
x-litellm-cache-key: 3c3d9ef7...
x-litellm-model-api-base: http://mock-llm.../v1
x-litellm-version: 1.106.3
x-litellm-response-cost-* / x-litellm-key-spend / x-litellm-attempted-* ...
```

经 ELB 后只剩 `x-hwc-call-id`。原始抓取：`.local/verify/upstream-headers.txt`。

流式响应头：

```text
HTTP/1.1 200 OK
content-type: text/event-stream; charset=utf-8
x-content-type-options: nosniff
x-hwc-call-id: 00000000-0000-4000-8000-000000000000
```

错误响应（响应体和响应头都没有特征）：

```text
HTTP/1.1 400 Bad Request
x-hwc-call-id: 00000000-0000-4000-8000-000000000000

{"error":{"message":"/chat/completions: Invalid model name passed in model=not-a-model. ...","type":"invalid_request_error","param":null,"code":"400"}}
```

## 4. 实际耗时

这次运行不是一次干净通过；下面的计时把部署时间和排障时间分开。

| 阶段 | 墙钟时间 | 说明 |
|---|---|---|
| `apply-infra` 第一次 | 16:57:23 → 17:02:39（5m16s） | 在 KMS 等待处失败；已创建 41 个资源 |
| KMS 诊断 + 修复 + 重新 plan | 17:02 → 17:15（约 12m） | 给密钥别名加了两位随机后缀 |
| `apply-infra` 续跑 | 17:15:11 → 17:20:40（5m29s） | 创建 RDS、3 个节点、插件、数据库；共 52 个资源 |
| `deploy-app` 第一次 | 17:21:30 → 17:21:38 | 失败：堡垒机没有 helm |
| 堡垒机 bootstrap / 绕行 | 17:21 → 17:43（约 22m） | cloud-init 从 `dl.k8s.io` 下载只有约 7–30 KB/s；改用 SSH 隧道 + 本地 helm/kubectl |
| Helm 安装（3 副本 + 迁移） | 约 17:43 → 17:47（4m） | release 创建完成；3/3 Ready |
| Gateway ELB 修复 | 17:47 → 18:01（约 14m） | 先是 L4 规格被拒，然后修 Lua 校验问题 |
| 模型发布 | 18:16 → 18:56（约 40m） | Redis 环境变量崩溃、fallback YAML 崩溃、两次回滚 |
| 最终验证 | 19:06 → 19:10（约 4m） | readiness、模型、JSON/SSE、错误、UI |

基础设施本身用了约 **10m45s 的 Terraform 时间**（5m16 + 5m29），中间被 KMS 问题打断。其余耗时是发现缺陷和恢复 Helm，不是正常部署时间。

## 5. 运行中发现并修复的缺陷

| 现象 | 根因 | 修复 |
|---|---|---|
| KMS `unexpected state '4', wanted target '2, 5'` | 上一次 destroy 把删除排到 7 天后；别名未释放 | 在 `key_alias` 后追加 `random_integer.kms_suffix` |
| Gateway `Programmed=False`，控制器日志 `l4_flavor_name/l4_flavor_id must be specified` | Envoy 数据面是 TCP Service；CCE 校验 L4 规格 | `l4_flavor_name = L4_flavor.elb.pro.max`（弹性），而不是 Ingress 的 L7 规格 |
| EnvoyExtensionPolicy `Invalid`：`attempt to call a non-function object` | Envoy 的 Lua header map 没有 `forEach()` | `for key, _ in pairs(headers) do` |
| EnvoyExtensionPolicy `Invalid`：5s 超时 | `getAtIndex()` 计数循环在校验器上永不终止 | 删除；改用 `pairs(headers)` |
| LiteLLM 崩溃 `ValueError: Item 'mock-alpha' is not a dictionary` | `router_settings.fallbacks` 被渲染成 YAML 映射 | 渲染为单键字典的列表 |
| LiteLLM 以 3 退出，Redis `127.0.0.1:6379` | chart 显式的 `env.REDIS_HOST` 覆盖了 Secret | 删除 Redis 默认值；值来自 `existingSecret` |
| Helm `another operation ... in progress` | 发布失败使 release 停在 `pending-upgrade` | `helm rollback` 到最后一次成功部署的版本，再升级 |

## 6. 尚未验证的内容 / 注意事项

- **Gateway 的 ELB 没有监听器 ACL。** CCE Envoy Gateway 插件根据 `EnvoyProxy` 注解创建 ELB，Ingress 的 ACL 注解对它不生效。该模式下访问控制仅在 VPC 级。如果客户要求在 ELB 上强制 `client_cidrs`，请用 Ingress 模式，或在前面加一层安全组 / NACL；这需要做设计决策。
- **TLS 关闭。** Gateway 监听器是 HTTP/80。Gateway API 路径上的 TLS 尚未验证过。
- **UI 验证只是抓取 HTML，不是交互式登录或截图。** `/ui/` 经 ELB 返回了 200 HTML；Admin UI 的操作流程没有走过。
- **没有测试 provider 路由。** 两个模型指向同一个 mock Service；真实 provider 返回 5xx/429 时的 fallback 行为仍未证明。
- 上一次运行遗留的旧 KMS 密钥仍在 7 天待删除窗口内。Terraform 已不再引用它，它会自行消失。

## 7. 下一次单次部署会更快吗？

会，而且明显更快：这次的墙钟时间大部分是一次性排障，上述修复现在已进入 chart/Terraform。

干净路径的估计（镜像已在 SWR，堡垒机工具齐备）：

| 步骤 | 估计 |
|---|---|
| `preflight` + `plan` | 2–3 min |
| `apply-infra`（全新） | 12–15 min |
| `deploy-app`（迁移 + 3 副本） | 4–5 min |
| `gateway`（ELB + Programmed） | 2–3 min |
| mock + 模型发布 | 3–4 min |
| 验证 | 1–2 min |
| **合计** | **约 24–32 min** |

本次从第一次 apply 到最终验证约 2h13m。节省来自：没有 KMS 重试（约 12m）、没有堡垒机下载等待（约 22m）、没有 L4 规格被拒的循环（约 14m）、没有 Redis/fallback 回滚周期（约 40m）。

剩余瓶颈：**堡垒机 bootstrap**。`cloud-init` 从 `dl.k8s.io` 拉 kubectl 只有约 17 KB/s；helm 现在从华为云镜像源获取（该区域 17 MB 用时 0.66 秒）。要消除 kubectl 的等待，制作一个带 `/usr/local/bin/kubectl` 和 `/usr/local/bin/helm` 的私有 IMS 镜像并设置 `bastion_image_name`；命令已存在时 bootstrap 会跳过两个下载。这是可重复的客户部署的推荐路径。保留操作机侧 SSH 隧道 + 本地工具的做法也能用，但会让操作者笔记本成为部署路径的一环，不是交付模型。

除此之外，`apply-infra` 的耗时主要是 CCE 集群创建（约 5 分钟）、3 个节点（约 4–5 分钟）和 RDS HA（约 5 分钟），在依赖允许处并行执行。
