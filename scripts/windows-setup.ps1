#Requires -Version 5.1
<#
.SYNOPSIS
One-time Windows 11/10 WSL2 bootstrap for this repository.

.DESCRIPTION
Checks Windows, wsl.exe, the Ubuntu distro and WSL version 2. With -Install it
launches the elevated `wsl --install -d Ubuntu` (or a repair command) and tells
you to reboot. Without -Install it only reports what is missing.

The deployment itself still runs inside WSL:

  wsl -d Ubuntu
  cd ~/src/huaweicloud-ha-litellm-deploy
  ./scripts/deploy.sh setup

.PARAMETER Install
Run the elevated WSL installation/repair. Requires a UAC confirmation and may
require a Windows reboot.

.PARAMETER Distro
WSL distro name, default Ubuntu.
#>
[CmdletBinding()]
param(
    [switch] $Install,
    [string] $Distro = 'Ubuntu'
)

$ErrorActionPreference = 'Stop'

function Fail([string] $Message) {
    Write-Host "[fail] $Message" -ForegroundColor Red
    exit 2
}

function Run-Elevated([string] $Command) {
    try {
        $proc = Start-Process -FilePath powershell.exe -Verb RunAs -Wait -PassThru `
            -ArgumentList @('-NoProfile', '-Command', $Command)
        return $proc.ExitCode
    } catch {
        Fail "Elevation was cancelled or failed: $($_.Exception.Message)"
    }
}

if ($env:OS -ne 'Windows_NT') {
    Fail 'This bootstrap is for Windows; on Linux/macOS run ./scripts/deploy.sh setup.'
}

$build = [Environment]::OSVersion.Version.Build
if ($build -lt 19041) {
    Fail "Windows build $build is too old for WSL2; Windows 10 2004 (19041) or Windows 11 is required."
}
Write-Host "[info] Windows build: $build" -ForegroundColor Cyan

if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
    if (-not $Install) {
        Write-Host '[todo] WSL2 is not installed. Run this once from an elevated PowerShell:' -ForegroundColor Yellow
        Write-Host "       wsl --install -d $Distro"
        Write-Host '       Then reboot, open Ubuntu, and run ./scripts/deploy.sh setup there.'
        exit 2
    }
    Write-Host "[info] installing WSL2 and $Distro (approve the UAC prompt)..." -ForegroundColor Cyan
    $code = Run-Elevated "wsl --install -d $Distro; exit `$LASTEXITCODE"
    if ($code -ne 0) { Fail "wsl --install exited $code; open Windows Update and retry." }
    Write-Host '[ok] WSL install command completed.' -ForegroundColor Green
    Write-Host '[next] Reboot if Windows asks. Then open Ubuntu, clone the repo inside WSL, and run:' -ForegroundColor Yellow
    Write-Host '       ./scripts/deploy.sh setup' -ForegroundColor Yellow
    exit 0
}

& wsl.exe -d $Distro -- true 2>$null
if ($LASTEXITCODE -ne 0) {
    if (-not $Install) {
        Write-Host "[todo] WSL is installed but the '$Distro' distro is missing." -ForegroundColor Yellow
        Write-Host "       wsl --install -d $Distro"
        exit 2
    }
    Write-Host "[info] installing $Distro (approve the UAC prompt)..." -ForegroundColor Cyan
    $code = Run-Elevated "wsl --install -d $Distro; exit `$LASTEXITCODE"
    if ($code -ne 0) { Fail "wsl --install -d $Distro exited $code." }
    Write-Host '[next] Open Ubuntu from the Start menu and run ./scripts/deploy.sh setup inside it.' -ForegroundColor Yellow
    exit 0
}

$kernel = (& wsl.exe -d $Distro -- uname -r 2>$null | Select-Object -First 1)
if (-not [string]::IsNullOrWhiteSpace($kernel) -and $kernel -notmatch 'WSL2|microsoft-standard') {
    if (-not $Install) {
        Write-Host "[todo] $Distro looks like WSL1 (kernel $($kernel.Trim()))." -ForegroundColor Yellow
        Write-Host "       wsl --set-version $Distro 2"
        Write-Host '       Then rerun this script.'
        exit 2
    }
    Write-Host "[info] converting $Distro to WSL2 (approve the UAC prompt)..." -ForegroundColor Cyan
    $code = Run-Elevated "wsl --set-version $Distro 2; exit `$LASTEXITCODE"
    if ($code -ne 0) { Fail "wsl --set-version $Distro 2 exited $code." }
}

Write-Host "[ok] WSL2 and '$Distro' are ready." -ForegroundColor Green
Write-Host '[next] Open Ubuntu, clone the repo inside the WSL filesystem, and run:' -ForegroundColor Cyan
Write-Host '       ./scripts/deploy.sh setup' -ForegroundColor Cyan
exit 0
