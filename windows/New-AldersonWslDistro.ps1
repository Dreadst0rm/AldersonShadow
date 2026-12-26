# Creates a dedicated, one-time WSL 2 distro for Alderson and installs the package inside it.
# Run from Windows PowerShell on the evaluation PC when you are ready to proceed.
#
#   .\New-AldersonWslDistro.ps1 -RootfsTar C:\path\ubuntu-rootfs.tar
#
# The rootfs must be a Linux root filesystem tarball that WSL can import
# (for example an Ubuntu WSL rootfs .tar, or one exported with "wsl --export").
# This script does not download a rootfs and does not change any existing distro.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RootfsTar,
    [string]$DistroName = "AldersonShadow",
    [string]$InstallDir = "$env:LOCALAPPDATA\AldersonShadow"
)

$ErrorActionPreference = "Stop"

if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
    throw "wsl.exe not found. WSL must already be installed. This script does not install WSL."
}
if (-not (Test-Path $RootfsTar)) { throw "Rootfs tarball not found: $RootfsTar" }

$existing = (wsl.exe --list --quiet) -replace "`0", "" | ForEach-Object { $_.Trim() } | Where-Object { $_ }
if ($existing -contains $DistroName) {
    throw "A WSL distro named $DistroName already exists. Remove it first or choose another -DistroName."
}

$PackageDir = Split-Path -Parent $PSScriptRoot
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null

Write-Host "Importing $RootfsTar as WSL distro $DistroName into $InstallDir"
wsl.exe --import $DistroName $InstallDir $RootfsTar --version 2
if ($LASTEXITCODE -ne 0) { throw "wsl --import failed." }

# Translate the Windows package path to a WSL path.
$drive = $PackageDir.Substring(0, 1).ToLower()
$wslPkg = "/mnt/$drive" + ($PackageDir.Substring(2) -replace "\\", "/")

Write-Host "Installing Alderson inside $DistroName (localhost only, shadow mode)"
wsl.exe -d $DistroName -- bash -lc "sed -i 's/\r$//' '$wslPkg'/wsl/*.sh; bash '$wslPkg/wsl/setup.sh'"
if ($LASTEXITCODE -ne 0) { throw "setup.sh failed inside $DistroName." }

Write-Host ""
Write-Host "Done. Next, inside the distro:"
Write-Host "  wsl -d $DistroName"
Write-Host "  ~/alderson-shadow/bin/start.sh"
Write-Host "  ~/alderson-shadow/bin/healthcheck.sh"
Write-Host "  ~/alderson-shadow/bin/score-sample.sh"
