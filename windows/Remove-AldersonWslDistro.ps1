# Removes the dedicated one-time Alderson WSL distro and its files.
# Run from Windows PowerShell. This deletes the distro's virtual disk, including any results
# still inside it. Copy results out first if you want to keep them:
#   wsl -d AldersonShadow -- bash -lc "cp -r ~/alderson-shadow/decisions /mnt/c/Users/<you>/Desktop/"
#
#   .\Remove-AldersonWslDistro.ps1

[CmdletBinding()]
param(
    [string]$DistroName = "AldersonShadow",
    [string]$InstallDir = "$env:LOCALAPPDATA\AldersonShadow",
    [switch]$Yes
)

$ErrorActionPreference = "Stop"

if ($DistroName -in @("", "Ubuntu", "Debian")) {
    throw "Refusing to remove distro '$DistroName'. This script only removes the dedicated Alderson distro."
}

if (-not $Yes) {
    $ans = Read-Host "Unregister WSL distro $DistroName and delete $InstallDir ? [y/N]"
    if ($ans -notmatch "^[Yy]$") { Write-Host "Cancelled."; exit 0 }
}

$existing = (wsl.exe --list --quiet) -replace "`0", "" | ForEach-Object { $_.Trim() } | Where-Object { $_ }
if ($existing -contains $DistroName) {
    wsl.exe --terminate $DistroName
    wsl.exe --unregister $DistroName
    if ($LASTEXITCODE -ne 0) { throw "wsl --unregister failed." }
    Write-Host "Unregistered $DistroName."
} else {
    Write-Host "No WSL distro named $DistroName is registered."
}

if (Test-Path $InstallDir) {
    Remove-Item -Recurse -Force $InstallDir
    Write-Host "Deleted $InstallDir."
}
