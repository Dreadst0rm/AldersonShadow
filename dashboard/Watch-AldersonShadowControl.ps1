# Watch-AldersonShadowControl.ps1
# Windows helper for the Alderson Shadow Dashboard Start/Stop Wi-Fi feed buttons.
# The dashboard runs inside WSL and cannot reliably start a Windows process, so it
# writes a request file. This helper carries out only two actions:
#   start-shadow  starts the continuous Wi-Fi shadow feed if it is not already running
#   stop-shadow   asks that feed to stop (same as Stop-AldersonWifiShadowFeed.ps1)
# It never stops or deletes Alderson, never unregisters a WSL distro, and never
# touches your default WSL distros (for example Ubuntu or Debian).

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$WinPkg = Join-Path $env:LOCALAPPDATA "AldersonShadow-pkg"
$OutDir = Join-Path $WinPkg "wifi-shadow"
$FeedScript = Join-Path $WinPkg "Start-AldersonWifiShadowFeed.ps1"
$pidFile = Join-Path $OutDir "feed.pid"
$stopFile = Join-Path $OutDir "feed.stop"
$stateFile = Join-Path $OutDir "feed.state"
$helperPidFile = Join-Path $OutDir "shadow-control-helper.pid"
$heartbeat = Join-Path $OutDir "shadow-control-helper.heartbeat"
$requestFile = Join-Path $OutDir "shadow-control-request.json"
$resultFile = Join-Path $OutDir "shadow-control-result.json"

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

if (Test-Path -LiteralPath $helperPidFile) {
    try {
        $existing = [int]((Get-Content -LiteralPath $helperPidFile | Select-Object -First 1).Trim())
        if ($existing -ne $PID) {
            $p = Get-Process -Id $existing -ErrorAction SilentlyContinue
            if ($p -and $p.ProcessName -match '^(powershell|pwsh)$') {
                Write-Output "Shadow control helper already running (pid $existing)."
                exit 0
            }
        }
    } catch { }
}
Set-Content -LiteralPath $helperPidFile -Value $PID -Encoding ascii

function Get-FeedProcess {
    if (-not (Test-Path -LiteralPath $pidFile)) { return $null }
    try {
        $feedPid = [int]((Get-Content -LiteralPath $pidFile | Select-Object -First 1).Trim())
    } catch { return $null }
    $proc = Get-Process -Id $feedPid -ErrorAction SilentlyContinue
    if (-not $proc) { return $null }
    if ($proc.ProcessName -notmatch '^(powershell|pwsh)$') { return $null }
    try {
        $cim = Get-CimInstance Win32_Process -Filter "ProcessId=$feedPid" -ErrorAction Stop
        if ($cim -and $cim.CommandLine -and ($cim.CommandLine -notmatch 'Start-AldersonWifiShadowFeed\.ps1')) {
            return $null
        }
    } catch { }
    return $proc
}

function Write-FeedState {
    $proc = Get-FeedProcess
    $state = if ($proc) { "running" } else { "stopped" }
    Set-Content -LiteralPath $stateFile -Value $state -Encoding ascii
    return $state
}

function Write-Result($obj) {
    $json = $obj | ConvertTo-Json -Compress -Depth 4
    $tmp = $resultFile + ".tmp"
    Set-Content -LiteralPath $tmp -Value $json -Encoding utf8
    Move-Item -LiteralPath $tmp -Destination $resultFile -Force
}

function Start-ShadowFeed {
    $proc = Get-FeedProcess
    if ($proc) {
        return @{ ok = $true; message = "Shadow feed is already running (pid $($proc.Id))."; feed_pid = $proc.Id }
    }
    if (-not (Test-Path -LiteralPath $FeedScript)) {
        return @{ ok = $false; error = "Feed script not found: $FeedScript" }
    }
    try {
        $health = Invoke-RestMethod -Uri "http://127.0.0.1:8080/healthz" -TimeoutSec 8
        if ($health.status -ne "ok") {
            return @{ ok = $false; error = "Alderson is not healthy, so the shadow feed was not started." }
        }
    } catch {
        return @{ ok = $false; error = "Alderson is not reachable on 127.0.0.1:8080. Start Alderson first." }
    }
    if (Test-Path -LiteralPath $stopFile) { Remove-Item -Force -LiteralPath $stopFile }
    $started = Start-Process -FilePath "powershell.exe" -WindowStyle Hidden -PassThru -ArgumentList @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", ('"' + $FeedScript + '"'),
        "-Watch", "-DurationSeconds", "0", "-IntervalSeconds", "30"
    )
    Start-Sleep -Seconds 4
    $proc = Get-FeedProcess
    if ($proc) {
        return @{ ok = $true; message = "Shadow feed started (pid $($proc.Id)). It scores and logs only."; feed_pid = $proc.Id }
    }
    return @{ ok = $false; error = "Shadow feed did not stay running. Launcher pid $($started.Id)." }
}

function Stop-ShadowFeed {
    $proc = Get-FeedProcess
    if (-not $proc) {
        Set-Content -LiteralPath $stateFile -Value "stopped" -Encoding ascii
        return @{ ok = $true; message = "Shadow feed was already stopped. Alderson itself was left running." }
    }
    Set-Content -LiteralPath $stopFile -Value "stop" -Encoding ascii
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 500
        if (-not (Get-FeedProcess)) {
            return @{ ok = $true; message = "Shadow feed stopped. Alderson itself was left running." }
        }
    }
    return @{ ok = $false; error = "Stop was requested, but the shadow feed is still running." }
}

try {
    while ($true) {
        Set-Content -LiteralPath $heartbeat -Value ((Get-Date).ToString("s")) -Encoding ascii
        [void](Write-FeedState)
        if (Test-Path -LiteralPath $requestFile) {
            $raw = ""
            try { $raw = Get-Content -Raw -LiteralPath $requestFile } catch { $raw = "" }
            Remove-Item -Force -LiteralPath $requestFile -ErrorAction SilentlyContinue
            $req = $null
            try { $req = $raw | ConvertFrom-Json } catch { $req = $null }
            if ($req -and $req.id -and $req.action) {
                $action = [string]$req.action
                if ($action -eq "start-shadow") {
                    $result = Start-ShadowFeed
                } elseif ($action -eq "stop-shadow") {
                    $result = Stop-ShadowFeed
                } else {
                    $result = @{ ok = $false; error = "Unknown action." }
                }
                $result.id = [string]$req.id
                $result.action = $action
                $result.feed_state = Write-FeedState
                Write-Result $result
            }
        }
        Start-Sleep -Seconds 1
    }
} finally {
    if (Test-Path -LiteralPath $helperPidFile) {
        $owner = ""
        try { $owner = (Get-Content -LiteralPath $helperPidFile | Select-Object -First 1).Trim() } catch { }
        if ($owner -eq [string]$PID) { Remove-Item -Force -LiteralPath $helperPidFile -ErrorAction SilentlyContinue }
    }
}
