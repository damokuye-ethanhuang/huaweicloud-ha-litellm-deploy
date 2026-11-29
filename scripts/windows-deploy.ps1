#Requires -Version 5.1
<#
.SYNOPSIS
Run the repository's Bash entry points from native Windows through WSL2.

.DESCRIPTION
The deployment scripts are Bash/Linux scripts. This wrapper does not pretend to
be a native port: it checks that WSL2 and the selected distro are available,
converts the repository path, rejects a /mnt/c checkout (chmod is a no-op
there), and executes the same ./scripts/deploy.sh stage inside WSL.

Examples:
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 host-check
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 preflight
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows-deploy.ps1 bastion-check --prepare

Hermes/DeepSeek or any other Windows agent should invoke this wrapper, or run
the agent itself inside WSL. Native PowerShell/cmd execution of the Bash
scripts is not supported.

.PARAMETER DeployArgs
Arguments forwarded to ./scripts/deploy.sh. With no arguments the wrapper runs
host-check, because starting a cloud operation without an environment check is
the failure this wrapper exists to prevent.

.PARAMETER RepoWslPath
Optional WSL path to the repository, for a wrapper copied to Windows while the
checkout lives inside WSL. Example: /home/me/src/huaweicloud-ha-litellm-deploy.
Without it the wrapper derives the path from its own location, including a
\\wsl$\<distro>\... UNC path.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [string[]] $DeployArgs = @(),

    [string] $RepoWslPath = ''
)

$ErrorActionPreference = 'Stop'

function Fail([string] $Message) {
    Write-Host "[fail] $Message" -ForegroundColor Red
    exit 2
}

if ($env:OS -ne 'Windows_NT') {
    Fail 'This wrapper is for native Windows; on Linux/macOS run ./scripts/deploy.sh directly.'
}
if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
    Fail 'WSL2 is required. Run: powershell -ExecutionPolicy Bypass -File .\scripts\windows-setup.ps1 -Install'
}

$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$distro = if ($env:WSL_DISTRO) { $env:WSL_DISTRO } else { 'Ubuntu' }

& wsl.exe -d $distro -- true 2>$null
if ($LASTEXITCODE -ne 0) {
    Fail "WSL distro '$distro' is not available. Run scripts\windows-setup.ps1 -Install (or 'wsl -l -v' and set WSL_DISTRO)."
}

$kernel = (& wsl.exe -d $distro -- uname -r 2>$null | Select-Object -First 1)
if (-not [string]::IsNullOrWhiteSpace($kernel) -and $kernel -notmatch 'WSL2|microsoft-standard') {
    Write-Host "[warn] $distro does not look like WSL2 (kernel $($kernel.Trim())). Run 'wsl -l -v' and 'wsl --set-version $distro 2' if needed." -ForegroundColor Yellow
}

if (-not [string]::IsNullOrWhiteSpace($RepoWslPath)) {
    $wslPath = $RepoWslPath.Trim()
    if (-not $wslPath.StartsWith('/')) {
        Fail "-RepoWslPath must be an absolute WSL path, for example /home/me/src/huaweicloud-ha-litellm-deploy"
    }
} elseif ($repo.StartsWith('\\wsl$\')) {
    # Invoked through \\wsl$\Ubuntu\home\...; wslpath does not reliably
    # translate this UNC form, so derive the Linux path directly.
    $rest = $repo.Substring('\\wsl$\'.Length)
    $parts = $rest -split '\\', 2
    $uncDistro = $parts[0]
    if ($uncDistro -ne $distro) {
        Fail "Script is inside WSL distro '$uncDistro' but WSL_DISTRO selects '$distro'."
    }
    $wslPath = '/' + ($parts[1] -replace '\\', '/')
} else {
    $converted = & wsl.exe -d $distro -- wslpath -a $repo 2>$null
    $convertExit = $LASTEXITCODE
    $wslPath = ($converted | Select-Object -First 1)
    if ($convertExit -ne 0 -or [string]::IsNullOrWhiteSpace($wslPath)) {
        Fail "Could not convert the repository path to a WSL path: $repo"
    }
    $wslPath = $wslPath.Trim()
    if ($wslPath -match '^/mnt/[A-Za-z]/') {
        Fail "Repository is under $wslPath. Clone it inside the WSL filesystem (for example ~/src/huaweicloud-ha-litellm-deploy); chmod 700 does not work on /mnt/c."
    }
}

& wsl.exe -d $distro -- test -x "$wslPath/scripts/deploy.sh" 2>$null
if ($LASTEXITCODE -ne 0) {
    Fail "scripts/deploy.sh is missing or not executable at $wslPath/scripts/deploy.sh"
}

# Quote one argument for bash. Single quotes are the only characters that need
# escaping, and the '\'' sequence closes, escapes and reopens the quote.
function Quote-Bash([string] $Value) {
    return "'" + $Value.Replace("'", "'\''") + "'"
}

if ($DeployArgs.Count -eq 0) {
    $DeployArgs = @('host-check')
}
$quotedArgs = ($DeployArgs | ForEach-Object { Quote-Bash $_ }) -join ' '
$command = "cd $(Quote-Bash $wslPath) && exec ./scripts/deploy.sh $quotedArgs"

Write-Host "[info] WSL distro: $distro" -ForegroundColor Cyan
Write-Host "[info] repo:       $wslPath" -ForegroundColor Cyan
Write-Host "[info] stage:      $($DeployArgs -join ' ')" -ForegroundColor Cyan

$wslArgs = @('-d', $distro, '--', 'bash', '-lc', $command)
& wsl.exe @wslArgs
exit $LASTEXITCODE
