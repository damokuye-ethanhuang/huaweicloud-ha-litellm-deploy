> [English](operations.md) | **中文**

# 运维

## 日常检查

```bash
kubectl -n litellm get deploy,pods
kubectl -n litellm get pdb
curl -s http://<elb-private-ip>/health/readiness | jq
```

readiness 返回内容会报告 `db: connected|disconnected`；访问不到 PostgreSQL 的 Pod 会在几个探测周期内把自己从 ELB 轮询中摘除。

## 扩缩容

### Pod

```bash
helm upgrade litellm charts/litellm -n litellm \
  --reuse-values --set replicaCount=5
```

增加副本之前，先核对连接预算：

```
replicas x workers x database_connection_pool_limit  <  RDS max_connections
```

默认值下（1 个 worker，连接池 10），5 个副本需要 50 个连接。网关启动时会记录单 Pod 预算，实际数字在日志里：

```
Postgres connection budget per pod = 1 worker(s) x writer connection_limit 10 = up to 10 connections
```

默认关闭自动扩缩容。如果启用，`maxReplicas` 要按数据库上限来定，而不只看 CPU：LiteLLM 需要几分钟才能就绪（启动探针允许 300 秒），迟到的副本缓解不了尖峰。

### 工作节点

```yaml
# deploy-inputs.yaml
- key: nodes_per_az
  value: 2
```

然后依次执行 `preflight`、`plan`、`apply-infra`，apply 会调整每个节点池。在控制台手工扩容会被下一次 apply 改回去。

## 升级 LiteLLM

迁移在滚动更新之前执行，且数据库不支持安全降级。

1. 阅读跨越的每个版本的发布说明，留意 "action required" 和迁移变更。
2. 手动做一次 RDS 备份（或确认自动备份已完成）。
3. 修改 `deploy-inputs.yaml` 中的 `litellm_version`（不要改 `terraform.tfvars`，它是生成文件）。
4. `make deploy-app`。

过程如下：

- Helm 以 `pre-upgrade` hook 运行迁移 Job（`litellm --skip_server_startup`，`DISABLE_SCHEMA_UPDATE=false`）；
- 只有它成功后 Deployment 才滚动更新，一次一个 Pod，`maxSurge: 1`、`maxUnavailable: 0`；
- 整个滚动过程中，就绪的 Pod 持续服务。

先在生产库的恢复副本上测一下迁移耗时。大库上耗时主要在用量日志索引构建。

### 回滚

```bash
helm -n litellm history litellm
helm -n litellm rollback litellm <revision>
```

回滚镜像**不会**撤销 schema 变更。如果新版本已经应用过迁移，旧版本可能启动失败；此时应恢复数据库快照。

## 备份与恢复

| 数据 | 机制 | RPO |
|---|---|---|
| PostgreSQL | RDS 自动备份，`rds_backup_keep_days`（默认 7） | 备份窗口 |
| Redis | DCS 持久化；缓存丢失可以接受 | 仅缓存 |
| Kubernetes 对象 | Git（本仓库） | 提交 |
| 机密 | CSMS 版本 + Terraform state | 上次 apply |

恢复步骤：

1. 把 RDS 备份恢复到一个**新**实例（控制台或 `huaweicloud_rds_restore`）。
2. 把 `DATABASE_URL` 指向新端点：更新 Kubernetes Secret。
3. `kubectl -n litellm rollout restart deploy/litellm`。
4. 如果恢复的快照比运行中的镜像旧，运行 `scripts/migrate.sh`。

## 密钥轮换

| 密钥 | 可否轮换 | 步骤 |
|---|---|---|
| 主密钥 | 可以 | 更新 `LITELLM_MASTER_KEY`，重启 Pod，把新密钥发给管理员 |
| 盐密钥 | **不可以** | 它加密数据库中的 provider 凭据；轮换后这些凭据无法读取 |
| 数据库密码 | 可以 | 在 RDS 修改 → 更新 Secret → 重启；同时更新 CSMS |
| Redis 密码 | 可以 | 在 DCS 修改 → 更新 Secret → 重启 |
| Provider 密钥 | 可以 | 编辑 `$LITELLM_DEPLOY_HOME/secrets/app.env` → `make deploy-app` |

主密钥轮换是硬切换：LiteLLM 同一时间只接受一个主密钥。先公告时间窗口，更新 Secret，重启，再给所有使用旧密钥的自动化重新配置。

## 证书轮换

1. 在 SCM 上传续期后的证书并推送到 ELB。
2. 把新的 ELB 证书 ID 填入 `certificate_id`。
3. `terraform apply`，然后 `make deploy-app`（注解会被重写）。

验证方式：

```bash
openssl s_client -connect <elb-private-ip>:443 -servername <your-domain> </dev/null 2>/dev/null |
  openssl x509 -noout -dates -subject
```

## 告警

告警需显式启用（`enable_alarms = true`），因为 Cloud Eye 指标名和维度因区域而异。`terraform/examples/cce-ha/main.tf` 中的默认定义监控 ELB 不健康后端指标。在 CES 控制台确认你所在区域的指标名之后，再添加 RDS/DCS 指标。

设置了 `alarm_email` 时 SMN 会发一封确认邮件；确认之前订阅不会投递任何消息。

## 处置手册

| 症状 | 首要动作 |
|---|---|
| ELB 返回 502 | `kubectl -n litellm get pods`；检查 readiness 和 Service targetPort |
| Service 一直 `Pending` | 对照 CCE 版本检查 `scripts/deploy-app.sh` 中的 ELB 注解 |
| Pod `CrashLoopBackOff` | `kubectl logs`；通常是数据库 URL 或缺少 provider 密钥 |
| Readiness 503 `db: disconnected` | RDS 主备切换、安全组或连接数上限 |
| `too many clients already` | 调低 `database_connection_pool_limit` 或调高 RDS `max_connections` |
| `/v1/models` 返回 401 | 缺少 `Authorization: Bearer $LITELLM_MASTER_KEY` |
| 迁移 Job 失败 | `kubectl logs job/...`；修复数据库访问后重跑 `scripts/migrate.sh` |
| Provider 凭据无法读取 | 有人轮换了 `LITELLM_SALT_KEY`；重新录入凭据 |
| 镜像拉取错误 | 把镜像同步到 SWR 并更新 `litellm_image_repository` |

## 值班守则

- 绝不在控制台编辑 Terraform 创建的资源；下次 apply 会改回去。
- 绝不为了“重置”什么而删除 `litellm-secrets` Secret；里面有盐密钥。
- 发布历史中保留一个确认可用的镜像 tag 以备回滚。
