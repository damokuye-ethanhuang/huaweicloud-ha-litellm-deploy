> [English](credentials.md) | **中文**

# 凭据：如何把 AK/SK 带进部署而不泄露

AK/SK 是唯一需要人来提供的机密。其他的（数据库密码、LiteLLM 主密钥和盐密钥、Redis 密码）都由 Terraform 生成。本文是 [`secrets/README.md`](../secrets/README.md) 的详细版：密钥怎么交给部署、它在磁盘上碰哪些地方、用完后如何证明它已清除。

## 规则及其原因

1. **绝不出现在命令行上。** `terraform apply -var access_key=...` 会被主机上每个用户通过 `ps` 看到，会进入 shell 历史，并原样出现在 CI 日志里。
2. **绝不写进 `deploy-inputs.yaml`。** 该文件受版本跟踪；preflight 还会把值渲染进 `out/terraform.tfvars`。
3. **绝不发到聊天、工单或截图里。** 一旦发出，视为已泄露，到 IAM 里轮换密钥。删掉消息并不能删掉日志。
4. **磁盘上只放一处，权限 0600，位于仓库之外。** `$LITELLM_DEPLOY_HOME`（默认 `~/.litellm-deploy`）存在的意义就是让 `zip -r`、`git add -f` 或共享的 home 目录带不走密钥。

## 优先级

```
HW_ACCESS_KEY / HW_SECRET_KEY in the environment   (wins)
        ↓
$LITELLM_DEPLOY_HOME/secrets/hw.env                (0600 file)
        ↓
~/.huaweicloud/credentials                          (SDK profile)
```

环境变量优先，这样 CI runner 可以注入短期凭据而不在磁盘上写任何东西。这也意味着**导出过的密钥比文件活得久**：`creds.sh clear` 删除文件，但 shell 中已经 export 的变量仍是有效凭据。因此 `creds.sh check` 会因它而失败，并提示你 `unset`。

## 提供凭据的四种方式

| 方式 | 磁盘上留下什么 | 适用场景 |
|---|---|---|
| `./scripts/creds.sh set` | `hw.env` 0600 | 常规情况，交互式终端 |
| `export HW_ACCESS_KEY=… HW_SECRET_KEY=…` | 无 | CI，或以服务方式运行的 agent |
| `./scripts/creds.sh set --from-env` | `hw.env` 0600 | 值已经 export，非交互 |
| `~/.huaweicloud/credentials` | SDK profile | 主机上已经配置好 `hcloud`/SDK |

### 1. `creds.sh set`：一次真实会话

```
$ ./scripts/creds.sh set
AK (input is hidden):                     ← typed, not echoed
SK (input is hidden):                     ← typed, not echoed
project id [blank = default project]:     ← Enter
[ ok ] stored in /home/opt/.litellm-deploy/secrets/hw.env (AK ****)
[warn] after testing run: ./scripts/creds.sh clear
```

- 输入用 `read -rs` 读取：屏幕上不显示任何内容，旁观者只能看到提示语。
- `project id` 可选。留空表示使用该 AK 所属的项目；只有密钥需要操作另一个项目时才填。
- **agent 不能替你执行这一步。** stdin 不是终端时 `set` 会拒绝，这是有意的：

  ```
  $ ./scripts/creds.sh set </dev/null
  [fail] stdin is not a terminal; use --from-env or edit ~/.litellm-deploy/secrets/hw.env
  ```

它写出的文件：

```
# Written by scripts/creds.sh on 2026-10-26T16:47:05+03:00. Gitignored; clear it after testing.
HW_ACCESS_KEY=***
HW_SECRET_KEY=***
HW_PROJECT_ID=
```

权限 `chmod 600`，脚本会去掉首尾空白，以及从 Windows 复制带来的多余 `\r`。否则这类问题要很久以后才以难以理解的签名错误出现：

```
$ HW_ACCESS_KEY=' ak001 ' HW_SECRET_KEY=$'sk002\r' ./scripts/creds.sh set --from-env
[warn] stripped surrounding whitespace/CR from the pasted value
[ ok ] stored in /home/opt/.litellm-deploy/secrets/hw.env (AK ****)
```

### 2. 环境变量

```bash
export HW_ACCESS_KEY=***
export HW_SECRET_KEY=***
./scripts/deploy.sh plan
```

对于以服务方式运行的 agent，要把变量放进**它的**环境，而不是你手边打开的 shell：服务的 shell 不是你的 shell。以 Hermes 为例，是写进 `~/.hermes/.env` 然后重启进程；工具子进程继承服务启动时的环境。

代价：此后这个值就在进程环境里，任何 `env`、`printenv`、崩溃转储或子进程日志都可能把它暴露出来。超过一个会话的使用，优先用文件。

### 3. 导入已经 export 的值

```bash
export HW_ACCESS_KEY=*** HW_SECRET_KEY=***
./scripts/creds.sh set --from-env
```

同一个文件、同样的权限；适合不能弹提示的 bootstrap 脚本。

### 4. SDK profile

如果 `~/.huaweicloud/credentials` 里已经有

```ini
[default]
ak = ***
sk = ***
```

Terraform provider 会直接读取，不需要任何 `HW_*` 变量。这是唯一一种密钥不以本仓库管理的形式存在的方式，所以 `creds.sh clear` 删不掉它。共享主机上请自行清理。

## `status` 显示什么，以及为什么可以放心粘贴

```
$ ./scripts/creds.sh status
credentials file  /home/opt/.litellm-deploy/secrets/hw.env
                 present
source           file
HW_ACCESS_KEY    ****
HW_SECRET_KEY    ****
HW_PROJECT_ID    (default project)
state            configured
```

掩码规则：空值显示 `(empty)`；8 个字符及以下显示四个星号；更长的显示前四位 + `...` + 后四位。真实的 AK（约 20 个字符）显示为 `HPUA...1KCH`；40 个字符的 SK 同样只露出首尾各四个字符。

要贴到工单里的就是 `status` 的输出。它能证明凭据存在、来源和项目，又不会暴露到可用的程度。

## 四种失败情况及处理

| 报错 | 原因 | 处理 |
|---|---|---|
| `creds.sh: command not found` | `.` 不在 `PATH` 里；你在 `scripts/` 目录（或目录不对） | 在仓库根目录用 `./scripts/creds.sh set`，或在 `scripts/` 里用 `./creds.sh set` |
| `Permission denied` | 执行位丢失：从 FAT/NTFS 挂载点或丢了权限位的 zip 复制而来 | `chmod +x scripts/*.sh` |
| 文件明明存在却报 `No such file or directory` | CRLF 换行（`#!/usr/bin/env bash\r`） | `sed -i 's/\r$//' scripts/*.sh` |
| `stdin is not a terminal` | 在 CI、管道或 agent 工具里运行 | 在真实终端里运行，或用 `--from-env` |

一次排查全部四项：

```bash
cd ~/workspace/huaweicloud-ha-litellm-deploy
pwd
ls -l scripts/creds.sh                     # needs -rwx…
head -1 scripts/creds.sh | od -c | head -1 # must end with \n, not \r\n
```

## 证明凭据已清除

```bash
./scripts/creds.sh clear                 # removes hw.env
unset HW_ACCESS_KEY HW_SECRET_KEY        # if they were exported anywhere
./scripts/creds.sh check                 # exit 0 only if neither is reachable
./scripts/handoff.py scrub               # remove other runtime artifacts
./scripts/handoff.py check               # must print "clean"
```

`check` 有意同时检查环境变量和文件：遗忘在某个 shell 里的已导出凭据仍然是有效凭据。

## 一台主机上两套部署

让每个代码检出目录的 `LITELLM_DEPLOY_HOME` 指向不同位置，机密、渲染产物和堡垒机密钥就会彼此隔离：

```bash
export LITELLM_DEPLOY_HOME=~/.litellm-deploy-acme
./scripts/creds.sh set
```

不这样做的话，第二个项目会不声不响地复用第一个项目的 `hw.env`。

## Windows 和 WSL2

以上内容都假设是 POSIX 终端。在 WSL2 下，文件落在 WSL 文件系统中，权限 0600，行为与 Linux 完全一致。在 Git Bash 中，对 `/c/...` 路径的 `chmod` 不生效，`creds.sh set` 可能执行成功，但其他 Windows 用户仍能读取该文件。这也是受支持的 Windows 路径选 WSL2 的又一个原因（见 [README](../README.zh-CN.md) 中的平台表格）。
