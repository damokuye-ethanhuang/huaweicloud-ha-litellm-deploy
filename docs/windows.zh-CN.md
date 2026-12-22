> [English](windows.md) | **中文**

# Windows 与 WSL2

部署入口是 Bash 脚本。它们不是原生 Windows 移植版，假装它是，部署就会在 `apply-infra` 进行 20 分钟后失败。在 Windows 机器上使用本仓库有两种受支持的方式：

| 环境 | 状态 | 在哪里运行 |
|---|---|---|
| Windows 10/11 + WSL2 Ubuntu，使用 wrapper | **支持** | PowerShell 启动 wrapper；`deploy.sh` 在 WSL2 内运行 |
| Windows 10/11 + WSL2 Ubuntu，直接使用 | **支持** | 所有命令在 Ubuntu shell 内执行 |
| Windows + Git Bash | 不支持 | 路径转换和 `chmod` 行为与 Linux 不同 |
| Windows PowerShell / cmd 直接跑 Bash | 不支持 | 使用 wrapper 或 WSL2 |

Windows wrapper 是**启动器，不是移植版**：它检查 WSL2、转换仓库路径、拒绝 `/mnt/c` 下的检出，然后把阶段名转发给发行版内的 `./scripts/deploy.sh`。它自己不运行 Terraform、Helm 或 Bash 脚本。

## 1. 安装 Linux 环境

在 Windows PowerShell 中进入仓库目录，让 bootstrap 检查 Windows 版本号、`wsl.exe`、发行版以及是 WSL1 还是 WSL2：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-setup.ps1 -Install
```

`-Install` 在 UAC 提示后以提升权限执行 `wsl --install -d Ubuntu`（或修复命令）。不带 `-Install` 时只报告缺什么以及应执行的确切命令。Windows 可能要求重启；重启后打开 Ubuntu。

手工等价命令：

```powershell
wsl --install -d Ubuntu
```

如 Windows 要求则重启，然后确认发行版和版本：

```powershell
wsl -l -v
```

发行版必须使用 WSL **版本 2**。否则：

```powershell
wsl --set-version Ubuntu 2
wsl --set-default-version 2
```

打开 Ubuntu，在里面操作：

```bash
sudo apt-get update
sudo apt-get install -y git
git clone https://github.com/damokuye-ethanhuang/huaweicloud-ha-litellm-deploy.git ~/src/huaweicloud-ha-litellm-deploy
cd ~/src/huaweicloud-ha-litellm-deploy
./scripts/deploy.sh setup
```

**不要** clone 到 `/mnt/c` 下（例如 `C:\Users\...`）。`chmod 700` 在 Windows 挂载点上不生效，运行时机密得不到保护。要 clone 到 Linux home 下（`~/src/...`）。

## 2. 从 PowerShell 使用 wrapper

在仓库目录中：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 setup
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 host-check
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 preflight
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 plan
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 bastion-check --prepare
```

不带参数时 wrapper 运行 `host-check`。它会拒绝：

- 非 Windows 的机器；
- 缺少 `wsl.exe`；
- 缺少发行版（默认 `Ubuntu`；用 `WSL_DISTRO` 覆盖）；
- 位于 `/mnt/c` 下的仓库。

脚本名之后的所有内容原样转发给 `deploy.sh`。只能调用 `cmd.exe` 的 agent 可以用垫片，它调用同一个 wrapper：

```cmd
scripts\windows-deploy.cmd host-check
```

如果代码检出在 WSL 内而你从 Windows 调用 wrapper，使用其 UNC 路径：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File \\wsl$\Ubuntu\home\<user>\src\huaweicloud-ha-litellm-deploy\scripts\windows-deploy.ps1 host-check
```

或者只把 wrapper 复制到 Windows，并显式传入 WSL 中的仓库路径：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\windows-deploy.ps1 -RepoWslPath /home/<user>/src/huaweicloud-ha-litellm-deploy host-check
```

## 3. Hermes、DeepSeek 和其他 Windows agent

通过 **PowerShell** 执行命令的 agent 可以使用 wrapper：

```text
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\windows-deploy.ps1 host-check
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\windows-deploy.ps1 bastion-check --prepare
scripts\windows-deploy.cmd host-check
```

能在 **WSL** 内执行的 agent 应直接运行命令：

```text
wsl.exe -d Ubuntu -- bash -lc "cd ~/src/huaweicloud-ha-litellm-deploy && ./scripts/deploy.sh setup"
```

agent 配置规则：

- 把 agent 的 shell / 工作目录设为 WSL 路径，或让 wrapper 成为唯一允许的命令前缀。不要让它用 Git Bash 或 `cmd /c` 执行部署阶段。
- agent 不得把 WSL 路径转换回 `C:\...`。
- `creds.sh set` 必须在 **WSL 内**运行。Windows 环境变量不能可靠地代替 WSL shell 的环境；把 AK/SK 放在 WSL 运行时文件里，或在同一个 WSL shell 中 export。
- 堡垒机密钥和运行时目录在 WSL 内（`~/.litellm-deploy`），不在 Windows 用户目录。不要把它们复制到 `C:\`。
- 如果 agent 运行在 Windows 侧但用 WSL 执行命令，仓库应留在 WSL 内，`\\wsl$\...` 路径只当作只读的便利访问。

## 4. 环境检查，按顺序

1. **Windows 侧：** `windows-setup.ps1 -Install` 安装或修复 WSL2；`windows-deploy.ps1` wrapper 检查 `wsl.exe`、发行版和路径。
2. **WSL 侧：** `./scripts/deploy.sh setup` 安装缺失工具，然后运行 `host-check`（OS/WSL、`/mnt/c`、工具链、磁盘、ssh、运行时目录和掩码后的凭据）。
3. **堡垒机侧：** `apply-infra` 之后，运行 `./scripts/deploy.sh bastion-check --prepare`，在 `deploy-app` 之前检查并预下载 kubectl/helm 和基础软件包。

这些检查固化了 [`deployment-optimizations.md`](deployment-optimizations.md) 第 6、8、9、10 节的现场记录，以及 [`deployment.zh-CN.md`](deployment.zh-CN.md) 中的一次性准备步骤。

## 5. 故障排查

| 现象 | 原因 | 处理 |
|---|---|---|
| `WSL distro 'Ubuntu' is not available` | 发行版名称不同或未安装 WSL | `wsl -l -v`；设置 `WSL_DISTRO` 或安装 Ubuntu |
| `Repository is under /mnt/c/...` | 代码检出在 Windows 文件系统上 | clone 到 WSL 内，例如 `~/src/...` |
| `wslpath` 转换失败 | WSL 未运行 / 发行版不对 | `wsl -d Ubuntu -- true` 后重试 |
| `chmod: Operation not permitted` | 仓库在 `/mnt/c` 上或用了 Git Bash | 把仓库移到 WSL 内；不要用 Git Bash |
| PowerShell 阻止脚本运行 | 执行策略 | 本次调用加 `-ExecutionPolicy Bypass`，或为当前用户设置 |
| WSL 中缺少 Terraform/Helm | 工具只装在 Windows 上 | 在 WSL 内运行 `./scripts/deploy.sh setup` |
| 笔记本休眠时 `apply-infra` 中断 | 在客户端机器上执行长时间云操作 | 条件允许时在云上 Linux 虚机里运行 agent |

## 限制

- wrapper 不会让脚本变成原生 Windows 程序，它们仍在 WSL2 中运行。
- WSL2 仍是客户端机器。笔记本休眠、VPN 变化和 SSH 断线都可能打断 20-40 分钟的 `apply-infra`。仍推荐用云上的一台小型 Linux 虚机作为操作机。
- 堡垒机是另一台独立的 Linux 主机。wrapper 从不在上面安装仓库或桌面工具链；`--remote` 只上传 bundle，`bastion-check --prepare` 只安装堡垒机的 kubectl/helm 软件包。
