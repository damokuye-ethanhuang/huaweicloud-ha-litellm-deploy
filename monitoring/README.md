# 监控接入 / Monitoring

日志 → **LTS**，指标 → **AOM**，看板 → **本机 Grafana**。所有链路都在内网，
Grafana 不需要公网暴露：它主动去拉 AOM 的 Prometheus 兼容端点。

```
Pod stdout ──► LTS 日志组/流        ──► Grafana (Loki 不适用，LTS 用其 SQL/API)
Pod /metrics (4000) ──► AOM ──► Prometheus 兼容 API ──► 本机 Grafana
AOM 告警规则 ──► SMN 主题 ──► 短信 / 邮件 / IM
```

## 1. 日志进 LTS

`log_backend: lts` 时全部由 Terraform 配置，不需要控制台操作：

| 日志 | 去向（`observability` 输出） | 由谁配置 |
| --- | --- | --- |
| 所有命名空间的容器 stdout/stderr | `lts_app_stream_id` | `huaweicloud_lts_cce_access` + 主机组 `k8s-log-<集群 ID>` |
| ELB 访问日志（standalone） | `lts_log_stream_id` | apply 时绑定 |
| ELB 访问日志（ingress） | `lts_log_stream_id` | Ingress 建好后运行 `./scripts/deploy.sh elb-logs` |
| gateway 模式 | — | 四层 ELB 没有访问日志，请求记录看 Envoy 的 stdout（在 app 流里） |

`terraform output observability` 里的 `elb_access_log_bound` 显示 ELB 访问日志是否已绑定。
采集靠节点上的 ICAgent；如果 CCE 打开了“采集容器标准输出到 AOM”，stdout 只会进 AOM，需要关掉。

验证：

```bash
hcloud lts list-logs --log_group_id <id> --log_stream_id <id> --limit 5
```

LiteLLM 的每个请求在 stdout 有一行 JSON，可用 LTS SQL 直接查慢请求：

```sql
SELECT request_id, model, total_tokens, latency
FROM <stream>
WHERE latency > 30
ORDER BY latency DESC
LIMIT 50
```

## 2. 指标进 AOM

chart 打开了 LiteLLM 的 `prometheus` 回调，并用独立的指标端口
（`metrics.port`，默认 `4001`，LiteLLM ≥ 1.101 的 `PROMETHEUS_METRICS_PORT`）
暴露 `/metrics/`。Pod 采集注解指向这个端口：

```yaml
podAnnotations:
  prometheus.io/scrape: "true"
  prometheus.io/port: "4001"
  prometheus.io/path: "/metrics/"
  prometheus.io/allow: "true"
```

**谁能访问 `/metrics`**（`values.yaml` → `metrics`）：

| 入口 | 结果 | 由什么保证 |
|---|---|---|
| 调用方经 ELB / Envoy Gateway 访问 `/metrics` | Gateway 模式直接 404；Ingress 模式要求 LiteLLM Key（`require_auth_for_metrics_endpoint: true`） | `files/response_headers.lua` 的 `envoy_on_request`；`litellm_settings` |
| 任何人访问 `4001` 端口经 ELB | 不可达 | `4001` 不在 Service 上，ELB / Gateway 只转发 `4000` |
| 集群内 Pod 访问 `4001` | 只放行 `metrics.networkPolicy.allowedNamespaces`（默认 `monitoring`、`kube-system`）和 `allowedCidrs` | `templates/networkpolicy.yaml` |

采集器不在这两个命名空间时，把它的命名空间加进 `allowedNamespaces`，否则采集会超时。
独立端口不做 Key 鉴权（LiteLLM 文档的设计），所以访问控制完全靠「不进 Service + NetworkPolicy」。

```bash
# 确认注解已生效
kubectl get pods -n litellm -o jsonpath='{.items[0].metadata.annotations}'

# 直连一个 Pod 看指标有没有出来（堡垒机上执行）
kubectl -n litellm port-forward deploy/litellm 4001:4001 &
curl -s localhost:4001/metrics/ | grep '^litellm_' | head -20
```

然后在 CCE 控制台启用 **Prometheus 插件**并指向 AOM（Terraform 的
`metric_backend="aom"` 分支已创建 AOM Prometheus 实例，端点见
`terraform output observability.aom_query_url`）。

## 3. 告警规则导入

```bash
# 规则文件是 AOM 告警规则的声明式描述，含阈值、窗口、runbook 链接
cat monitoring/alerting-rules.yaml
```

导入路径：AOM 控制台 → 告警管理 → 告警规则 → 导入。规则里 `${PROJECT_NAME}`
需要替换成你的项目名：

```bash
sed -i "s/\${PROJECT_NAME}/example-litellm/" monitoring/alerting-rules.yaml
```

规则按四组划分——**可用性 / 延迟 / 错误 / 饱和与依赖**。其中
`litellm-queueing-requests`（剩余槽位归零）是最有价值的先行指标：
用户还没感知到慢，它已经在告诉你该加副本了。

告警需要通知渠道，先建 SMN 主题并订阅：

```bash
hcloud smn create-topic --name litellm-alerts
hcloud smn subscribe --topic-urn <urn> --protocol email --endpoint ops@example.com
```

## 4. 本机 Grafana

```bash
docker run -d --name grafana -p 3000:3000 \
  -e GF_SECURITY_ADMIN_PASSWORD="$(terraform -chdir=terraform/examples/cce-ha output -raw grafana_admin_password 2>/dev/null || echo admin)" \
  grafana/grafana-oss:11.2.0
```

数据源指向 AOM 的 Prometheus 兼容端点：

```text
Configuration → Data sources → Add Prometheus
  URL: <terraform output -raw observability.aom_query_url>
  Auth: 华为云 AK/SK 或 AOM 提供的 Bearer Token
  Scrape interval: 30s
  HTTP method: POST          # AOM 的 query 接口只接受 POST
```

导入看板：

```bash
# Grafana → Dashboards → New → Import → Upload JSON file
monitoring/grafana-dashboard.json
```

看板分五段：总览（存活副本、QPS、失败占比、P95、fallback 速率）、
吞吐与延迟、错误与回退、容量与资源、数据层。

`datasource` 变量在导入后选你刚建的 Prometheus 数据源即可。

## 5. 指标名对照

| 面板用到 | 来源 | 说明 |
|---|---|---|
| `litellm_request_total_latency_metric` | LiteLLM | 直方图，算 P50/P95/P99 |
| `litellm_request_total_failures_metric` | LiteLLM | 计数器，按 model/status_code |
| `litellm_fallback_responses_metric` | LiteLLM | fallback 触发次数 |
| `litellm_remaining_requests_metric` | LiteLLM | 剩余并发槽位，饱和先行指标 |
| `litellm_deployment_cooled_down` | LiteLLM | 被路由摘流的模型数 |
| `kube_pod_status_ready` / `kube_pod_container_status_restarts_total` | kube-state-metrics | 就绪与重启 |
| `container_cpu_usage_seconds_total` | cAdvisor | CPU |
| `rds_cpu_util` / `rds_connections_usage` | AOM | RDS 指标 |
| `dcs_memory_usage` / `dcs_hit_ratio` | AOM | DCS 指标 |

> 指标名以 LiteLLM 1.106.3 的导出器为准。升级后先跑
> `curl :4000/metrics` 核对，再更新本表与告警规则——**改名会让告警静默失效**，
> 这是升级检查单里必查的一项。

## 6. 没有 Grafana 时的最低限度

只要两条命令就能判定健康：

```bash
kubectl -n litellm get pods                       # 3/3 Ready
./scripts/smoke-test.sh                           # readiness + models + 一次补全
```
