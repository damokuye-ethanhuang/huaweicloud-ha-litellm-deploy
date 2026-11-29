# Windows and WSL2

The deployment entry points are Bash scripts. They are not a native Windows
port, and pretending otherwise is how a deployment fails 20 minutes into
`apply-infra`. There are two supported ways to use this repository from a
Windows machine:

| Setup | Status | What runs where |
|---|---|---|
| Windows 10/11 + WSL2 Ubuntu, using the wrapper | **supported** | PowerShell starts the wrapper; `deploy.sh` runs inside WSL2 |
| Windows 10/11 + WSL2 Ubuntu, direct | **supported** | run every command inside the Ubuntu shell |
| Windows + Git Bash | unsupported | path translation and `chmod` differ from Linux |
| Windows PowerShell / cmd, direct Bash | unsupported | use the wrapper or WSL2 |

The Windows wrapper is a **launcher, not a port**: it checks WSL2, converts the
repository path, rejects a `/mnt/c` checkout, and forwards the stage to
`./scripts/deploy.sh` inside the distro. It does not run Terraform, Helm or the
Bash scripts itself.

## 1. Install the Linux environment

From the repository directory in Windows PowerShell, let the bootstrap check the
Windows build, `wsl.exe`, the distro and WSL1-vs-WSL2:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-setup.ps1 -Install
```

`-Install` launches the elevated `wsl --install -d Ubuntu` (or the repair
command) after a UAC prompt. Without `-Install`, it only reports what is
missing and the exact command to run. Windows may ask for a reboot; do it, then
open Ubuntu.

The manual equivalent is:

```powershell
wsl --install -d Ubuntu
```

Reboot if Windows asks, then confirm the distro and version:

```powershell
wsl -l -v
```

The distro must use WSL **version 2**. If it does not:

```powershell
wsl --set-version Ubuntu 2
wsl --set-default-version 2
```

Open Ubuntu and work there:

```bash
sudo apt-get update
sudo apt-get install -y git
git clone https://github.com/damokuye-ethanhuang/huaweicloud-ha-litellm-deploy.git ~/src/huaweicloud-ha-litellm-deploy
cd ~/src/huaweicloud-ha-litellm-deploy
./scripts/deploy.sh setup
```

Do **not** clone under `/mnt/c` (for example `C:\Users\...`). `chmod 700` is a
no-op on the Windows mount, so the runtime secrets would not be protected.
Clone under the Linux home (`~/src/...`).

## 2. Use the wrapper from PowerShell

From the repository directory:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 setup
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 host-check
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 preflight
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 plan
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 bastion-check --prepare
```

With no arguments the wrapper runs `host-check`. It rejects:

- a machine that is not Windows;
- a missing `wsl.exe`;
- a missing distro (default `Ubuntu`; override with `WSL_DISTRO`);
- a repository under `/mnt/c`.

Everything after the script name is forwarded verbatim to `deploy.sh`.
Agents that can only call `cmd.exe` can use the shim, which invokes the same
wrapper:

```cmd
scripts\windows-deploy.cmd host-check
```

If the checkout lives inside WSL and you invoke the wrapper from Windows, use
its UNC path:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File \\wsl$\Ubuntu\home\<user>\src\huaweicloud-ha-litellm-deploy\scripts\windows-deploy.ps1 host-check
```

Or copy only the wrapper to Windows and pass the WSL repository path explicitly:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\windows-deploy.ps1 -RepoWslPath /home/<user>/src/huaweicloud-ha-litellm-deploy host-check
```

## 3. Hermes, DeepSeek and other Windows agents

An agent that executes commands through **PowerShell** can use the wrapper:

```text
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\windows-deploy.ps1 host-check
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\windows-deploy.ps1 bastion-check --prepare
scripts\windows-deploy.cmd host-check
```

An agent that can execute inside **WSL** should run the commands directly:

```text
wsl.exe -d Ubuntu -- bash -lc "cd ~/src/huaweicloud-ha-litellm-deploy && ./scripts/deploy.sh setup"
```

Rules for agent configuration:

- Set the agent's shell/working directory to the WSL path, or make the wrapper
  the only allowed command prefix. Do not let it invoke Git Bash or `cmd /c` for
  deployment stages.
- The agent must not translate WSL paths back to `C:\...`.
- `creds.sh set` must run **inside WSL**. Windows environment variables are not a
  reliable substitute for the WSL shell; put AK/SK in the WSL runtime file or
  export them in the same WSL shell.
- The bastion key and runtime home live in WSL (`~/.litellm-deploy`), not in the
  Windows user profile. Do not copy them to `C:\`.
- If the agent runs on the Windows side but uses WSL for commands, keep the
  repository inside WSL and treat `\\wsl$\...` paths as read-only convenience.

## 4. Environment checks, in order

1. **Windows side:** `windows-setup.ps1 -Install` installs/fixes WSL2; the
   `windows-deploy.ps1` wrapper checks `wsl.exe`, the distro and the path.
2. **WSL side:** `./scripts/deploy.sh setup` installs missing tools and then
   runs `host-check` (OS/WSL, `/mnt/c`, toolchain, disk, ssh, runtime home and
   masked credentials).
3. **Bastion side:** after `apply-infra`, run
   `./scripts/deploy.sh bastion-check --prepare` to check and pre-download
   kubectl/helm and the basic packages before `deploy-app`.

The checks encode the field notes in
[`deployment-optimizations.md`](deployment-optimizations.md) sections 6, 8, 9
and 10, and the one-time setup in [`deployment.md`](deployment.md).

## 5. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `WSL distro 'Ubuntu' is not available` | distro has another name or WSL is not installed | `wsl -l -v`; set `WSL_DISTRO` or install Ubuntu |
| `Repository is under /mnt/c/...` | checkout on the Windows filesystem | clone inside WSL, for example `~/src/...` |
| `wslpath` conversion fails | WSL not running / wrong distro | `wsl -d Ubuntu -- true`, then retry |
| `chmod: Operation not permitted` | repository on `/mnt/c` or Git Bash | move the clone into WSL; do not use Git Bash |
| PowerShell blocks the script | execution policy | use `-ExecutionPolicy Bypass` for this invocation, or set it for the user |
| Terraform/Helm missing in WSL | tools were installed on Windows only | run `./scripts/deploy.sh setup` inside WSL |
| `apply-infra` dies when the laptop sleeps | long cloud operation on a client machine | run the agent on a Linux VM in the cloud when possible |

## Limits

- The wrapper does not make the scripts native Windows programs; it runs them
  in WSL2.
- WSL2 is still a client machine. Laptop sleep, VPN changes and a dropped SSH
  session can interrupt a 20-40 minute `apply-infra`. A small Linux VM in the
  cloud remains the recommended operator host.
- The bastion is a separate Linux host. The wrapper never installs the
  repository or the desktop toolchain there; `--remote` uploads the bundle and
  `bastion-check --prepare` installs only the bastion's kubectl/helm packages.
