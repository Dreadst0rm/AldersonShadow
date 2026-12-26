# Stops a running Wi-Fi shadow feed started with -Watch.
# Does not stop Alderson itself and does not remove the AldersonShadow distro.

$OutDir = "$env:LOCALAPPDATA\AldersonShadow-pkg\wifi-shadow"
$pidFile = Join-Path $OutDir "feed.pid"
$stopFile = Join-Path $OutDir "feed.stop"
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Set-Content -Path $stopFile -Value "stop" -Encoding ascii

if (Test-Path $pidFile) {
    $feedPid = (Get-Content $pidFile | Select-Object -First 1).Trim()
    Write-Output "Asked Wi-Fi shadow feed pid $feedPid to stop."
} else {
    Write-Output "No Wi-Fi shadow feed pid file. If a watch loop is running, the stop file will end it on the next check."
}
