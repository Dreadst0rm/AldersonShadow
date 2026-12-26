# Shadow-mode Wi-Fi / LAN telemetry feed for Alderson on a Windows evaluation PC.
#
# Reads, read-only and passively:
#   - this PC's Wi-Fi interface snapshot            (netsh wlan show interfaces)      kind=wlan-interface
#   - this PC's own TCP connections on the Wi-Fi IP (Get-NetTCPConnection)           kind=wifi-tcp
#   - this PC's own UDP endpoints on the Wi-Fi IP   (Get-NetUDPEndpoint)             kind=wifi-udp
#   - this PC's DNS client cache, if readable       (Get-DnsClientCache, optional)   kind=dns-cache
#   - recent WLAN-AutoConfig events                (Get-WinEvent, last 20)          kind=wlan-event
#   - NEW: devices in Windows' own ARP / neighbor cache on the Wi-Fi interface
#          (Get-NetNeighbor; no probes are sent)                                    kind=lan-neighbor  entity lan:<ip>
#   - NEW: nearby visible Wi-Fi networks / BSSIDs   (netsh wlan show networks mode=bssid;
#          reads the scan results Windows already keeps)                            kind=wlan-ap       entity wlan-ap:<bssid>
# Every event is POSTed to Alderson at http://127.0.0.1:8080/v1/score with
# tenant_id (default alderson-wifi-shadow) and surface "host_ebpf".
#
# What it CAN see:
#   - this PC's own TCP/UDP connections and WLAN events
#   - devices already present in this PC's passive ARP/neighbor table on the Wi-Fi subnet
#     (IP, MAC, neighbor state, and a hostname only if it is already in the local DNS cache or hosts file)
#   - nearby Wi-Fi access points: SSID, BSSID, authentication/encryption, signal, band, channel
#     (open / WEP / WPA(TKIP) networks and other BSSIDs using this PC's SSID are flagged in the raw text)
# What it CANNOT see without a router mirror/SPAN port, a router log export, or a Wazuh/agent feed:
#   - other devices' encrypted WPA2/WPA3 Wi-Fi traffic
#   - other devices' internal payloads, DNS lookups, or connections to each other or the internet
#   - devices that have not recently talked to this PC (they are simply absent from the neighbor cache)
#
# It does NOT capture packets, install Npcap/Wireshark or any driver, use monitor mode,
# scan ports, ping or otherwise probe other devices, do live DNS lookups, change the
# firewall, or block/alter any connection. Alderson only scores and logs (shadow mode).
#
# One-shot (default):
#   powershell -ExecutionPolicy Bypass -File .\Start-AldersonWifiShadowFeed.ps1
# Timed watch loop (stops after DurationSeconds):
#   powershell -ExecutionPolicy Bypass -File .\Start-AldersonWifiShadowFeed.ps1 -Watch -DurationSeconds 300 -IntervalSeconds 30
# Continuous watch loop (runs until Stop-AldersonWifiShadowFeed.ps1 is called):
#   powershell -ExecutionPolicy Bypass -File .\Start-AldersonWifiShadowFeed.ps1 -Watch -DurationSeconds 0 -IntervalSeconds 30
# Stop a watch loop:
#   powershell -ExecutionPolicy Bypass -File .\Stop-AldersonWifiShadowFeed.ps1

[CmdletBinding()]
param(
    [switch]$Watch,
    [int]$DurationSeconds = 60,
    [int]$IntervalSeconds = 30,
    [string]$ScoreUrl = "http://127.0.0.1:8080/v1/score",
    [string]$OutDir = "$env:LOCALAPPDATA\AldersonShadow-pkg\wifi-shadow",
    [string]$InterfaceAlias = "Wi-Fi",
    [string]$TenantId = "alderson-wifi-shadow",
    [string]$HostEntity = "host:eval-pc"
)

$ErrorActionPreference = "Stop"

if ($ScoreUrl -notmatch '^http://127\.0\.0\.1:8080/') {
    throw "Refusing to send telemetry anywhere except http://127.0.0.1:8080. Got: $ScoreUrl"
}
if ($IntervalSeconds -lt 5) { $IntervalSeconds = 5 }
if ($DurationSeconds -lt 0) { $DurationSeconds = 0 }

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$pidFile = Join-Path $OutDir "feed.pid"
$stopFile = Join-Path $OutDir "feed.stop"
$eventsFile = Join-Path $OutDir "wifi-events.jsonl"
$resultsFile = Join-Path $OutDir "wifi-scored.jsonl"
$summaryFile = Join-Path $OutDir "wifi-feed-summary.json"
$runStamp = Get-Date -Format "yyyyMMdd-HHmmss"
$runSummaryFile = Join-Path $OutDir ("wifi-feed-summary-" + $runStamp + "-pid" + $PID + ".json")

# If another feed loop is already alive, do not disturb it (do not clear its stop file,
# do not overwrite its pid file). A one-shot pass alongside a running watch loop is fine.
$otherFeedPid = $null
if (Test-Path -LiteralPath $pidFile) {
    try {
        $existingPid = [int]((Get-Content -LiteralPath $pidFile | Select-Object -First 1).Trim())
        if ($existingPid -ne $PID) {
            $p = Get-Process -Id $existingPid -ErrorAction SilentlyContinue
            if ($p -and $p.ProcessName -match '^(powershell|pwsh)$') { $otherFeedPid = $existingPid }
        }
    } catch { $otherFeedPid = $null }
}
if ($Watch -and $otherFeedPid) {
    throw "A Wi-Fi shadow feed loop is already running (pid $otherFeedPid). Stop it first with Stop-AldersonWifiShadowFeed.ps1."
}
if (-not $otherFeedPid) {
    if (Test-Path -LiteralPath $stopFile) { Remove-Item -Force -LiteralPath $stopFile }
    Set-Content -LiteralPath $pidFile -Value $PID -Encoding ascii
}
$ownsPidFile = (-not $otherFeedPid)

function Get-WifiSnapshot {
    $text = netsh wlan show interfaces | Out-String
    $get = {
        param($label)
        if ($text -match ("(?m)^\s*" + [regex]::Escape($label) + "\s*:\s*(.+?)\s*$")) { return $Matches[1].Trim() }
        return ""
    }
    [pscustomobject]@{
        Name = & $get "Name"
        Description = & $get "Description"
        State = & $get "State"
        Ssid = & $get "SSID"
        Bssid = & $get "BSSID"
        Band = & $get "Band"
        Channel = & $get "Channel"
        Radio = & $get "Radio type"
        Auth = & $get "Authentication"
        Cipher = & $get "Cipher"
        Signal = & $get "Signal"
        Rssi = & $get "Rssi"
        RxMbps = & $get "Receive rate (Mbps)"
        TxMbps = & $get "Transmit rate (Mbps)"
    }
}

function Get-ProcessName([int]$ProcessId) {
    if ($ProcessId -le 0) { return "unknown" }
    try { return (Get-Process -Id $ProcessId -ErrorAction Stop).ProcessName } catch { return "pid$ProcessId" }
}

function ConvertTo-SafeText([string]$s) {
    if ($null -eq $s) { return "" }
    $t = ($s -replace "[\r\n\t]+", " ") -replace "'", ""
    return $t.Trim()
}

function New-Event([string]$Raw, [string]$Entity, [string]$Surface, [string]$Kind) {
    [pscustomobject]@{
        raw = $Raw
        entity_id = $Entity
        tenant_id = $TenantId
        surface = $Surface
        kind = $Kind
    }
}

# Hostnames already known locally: DNS client cache (A/AAAA answers) and the hosts file.
# No DNS queries are sent.
function Get-LocalNameMap {
    $map = @{}
    try {
        foreach ($d in @(Get-DnsClientCache -ErrorAction Stop)) {
            $data = [string]$d.Data
            $name = [string]$d.Entry
            if ($data -and $name -and ($data -match '^\d+\.\d+\.\d+\.\d+$' -or $data -match ':')) {
                $k = $data.ToLower()
                if (-not $map.ContainsKey($k)) { $map[$k] = $name }
            }
        }
    } catch { }
    try {
        $hostsPath = Join-Path $env:SystemRoot "System32\drivers\etc\hosts"
        foreach ($line in @(Get-Content -LiteralPath $hostsPath -ErrorAction Stop)) {
            $l = ($line -replace '#.*$', '').Trim()
            if (-not $l) { continue }
            $parts = $l -split '\s+'
            if ($parts.Count -ge 2) {
                $k = $parts[0].ToLower()
                if (-not $map.ContainsKey($k)) { $map[$k] = $parts[1] }
            }
        }
    } catch { }
    return $map
}

function Test-NoiseAddress([string]$ip, [string]$mac) {
    if (-not $ip) { return $true }
    $a = $ip.ToLower()
    if ($a -eq '255.255.255.255' -or $a -eq '0.0.0.0' -or $a -eq '::') { return $true }
    # IPv4 multicast 224.0.0.0/4
    if ($a -match '^(\d+)\.' ) { $first = [int]$Matches[1]; if ($first -ge 224 -and $first -le 239) { return $true } }
    # IPv6 multicast ff00::/8
    if ($a -match '^ff') { return $true }
    $m = ([string]$mac).ToLower() -replace ':', '-'
    if ($m -eq 'ff-ff-ff-ff-ff-ff' -or $m -eq '00-00-00-00-00-00' -or -not $m) { return $true }
    if ($m -match '^01-00-5e' -or $m -match '^33-33' -or $m -match '^01-80-c2') { return $true }
    return $false
}

function Get-VisibleNetworks {
    $text = netsh wlan show networks mode=bssid | Out-String
    $list = New-Object System.Collections.Generic.List[object]
    $cur = $null
    $ap = $null
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^\s*SSID\s+\d+\s*:\s*(.*)$') {
            $cur = @{ Ssid = $Matches[1].Trim(); Auth = ""; Enc = ""; Type = "" }
            $ap = $null
            continue
        }
        if ($null -eq $cur) { continue }
        if ($line -match '^\s*Network type\s*:\s*(.+?)\s*$') { $cur.Type = $Matches[1]; continue }
        if ($line -match '^\s*Authentication\s*:\s*(.+?)\s*$') { $cur.Auth = $Matches[1]; continue }
        if ($line -match '^\s*Encryption\s*:\s*(.+?)\s*$') { $cur.Enc = $Matches[1]; continue }
        if ($line -match '^\s*BSSID\s+\d+\s*:\s*([0-9a-fA-F:]{17})') {
            $ap = [pscustomobject]@{ Ssid = $cur.Ssid; Type = $cur.Type; Auth = $cur.Auth; Enc = $cur.Enc; Bssid = $Matches[1].ToLower(); Signal = ""; Radio = ""; Band = ""; Channel = "" }
            $list.Add($ap)
            continue
        }
        if ($null -eq $ap) { continue }
        if ($line -match '^\s*Signal\s*:\s*(.+?)\s*$') { $ap.Signal = $Matches[1]; continue }
        if ($line -match '^\s*Radio type\s*:\s*(.+?)\s*$') { $ap.Radio = $Matches[1]; continue }
        if ($line -match '^\s*Band\s*:\s*(.+?)\s*$') { $ap.Band = $Matches[1]; continue }
        if ($line -match '^\s*Channel\s*:\s*(.+?)\s*$') { $ap.Channel = $Matches[1]; continue }
    }
    return $list
}

function Get-ApFlags($ap, [string]$connectedSsid, [string]$connectedBssid, [hashtable]$bssidBySsid) {
    $flags = New-Object System.Collections.Generic.List[string]
    $auth = ([string]$ap.Auth).ToLower()
    $enc = ([string]$ap.Enc).ToLower()
    if ($auth -match '^open' -and $enc -match 'none|^$') { $flags.Add("open-network") }
    elseif ($auth -match '^open') { $flags.Add("open-auth") }
    if ($auth -match 'wep' -or $enc -match 'wep') { $flags.Add("weak-wep") }
    if ($enc -match 'tkip') { $flags.Add("weak-tkip") }
    if ($auth -match 'wpa-personal|wpa-enterprise' -and $auth -notmatch 'wpa2|wpa3') { $flags.Add("weak-wpa1") }
    if ($connectedSsid -and $ap.Ssid -eq $connectedSsid -and $connectedBssid -and $ap.Bssid -ne $connectedBssid.ToLower()) {
        $flags.Add("same-ssid-other-bssid")
    }
    if ($flags.Count -eq 0) { return "none" }
    return ($flags -join ",")
}

function Collect-Events {
    $wifi = Get-WifiSnapshot
    $ssid = if ($wifi.Ssid) { $wifi.Ssid } else { "unknown" }
    $wifiIps = @(Get-NetIPAddress -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -ExpandProperty IPAddress)
    $events = New-Object System.Collections.Generic.List[object]
    $counts = @{ "wlan-interface" = 0; "wifi-tcp" = 0; "wifi-udp" = 0; "dns-cache" = 0; "wlan-event" = 0; "lan-neighbor" = 0; "wlan-ap" = 0 }

    $snap = "op=process_wlan kind=wlan-interface iface=$InterfaceAlias adapter='$(ConvertTo-SafeText $wifi.Description)' ssid='$(ConvertTo-SafeText $ssid)' bssid=$($wifi.Bssid) state=$($wifi.State) band='$($wifi.Band)' channel=$($wifi.Channel) radio=$($wifi.Radio) auth=$($wifi.Auth) cipher=$($wifi.Cipher) signal=$($wifi.Signal) rssi=$($wifi.Rssi) rx_mbps=$($wifi.RxMbps) tx_mbps=$($wifi.TxMbps) local_ip=$($wifiIps -join ',')"
    $events.Add((New-Event $snap $HostEntity "host_ebpf" "wlan-interface"))
    $counts["wlan-interface"]++

    $tcp = @(Get-NetTCPConnection -ErrorAction SilentlyContinue | Where-Object { $wifiIps -contains $_.LocalAddress })
    foreach ($c in $tcp) {
        $proc = Get-ProcessName ([int]$c.OwningProcess)
        $raw = "op=ebpf_connect kind=wifi-tcp proto=tcp iface=$InterfaceAlias ssid='$(ConvertTo-SafeText $ssid)' state=$($c.State) src=$($c.LocalAddress) sport=$($c.LocalPort) dst=$($c.RemoteAddress) dport=$($c.RemotePort) proc=$proc"
        $events.Add((New-Event $raw $HostEntity "host_ebpf" "wifi-tcp"))
        $counts["wifi-tcp"]++
    }

    $udp = @(Get-NetUDPEndpoint -ErrorAction SilentlyContinue | Where-Object { $wifiIps -contains $_.LocalAddress })
    foreach ($u in $udp) {
        $proc = Get-ProcessName ([int]$u.OwningProcess)
        $raw = "op=ebpf_connect kind=wifi-udp proto=udp iface=$InterfaceAlias ssid='$(ConvertTo-SafeText $ssid)' state=bound src=$($u.LocalAddress) sport=$($u.LocalPort) proc=$proc"
        $events.Add((New-Event $raw $HostEntity "host_ebpf" "wifi-udp"))
        $counts["wifi-udp"]++
    }

    try {
        $dns = @(Get-DnsClientCache -ErrorAction Stop)
        foreach ($d in $dns) {
            $name = [string]$d.Entry
            if (-not $name) { continue }
            $raw = "op=dns_query kind=dns-cache iface=$InterfaceAlias ssid='$(ConvertTo-SafeText $ssid)' qname=$(ConvertTo-SafeText $name) qtype=$($d.Type) status=$($d.Status)"
            $events.Add((New-Event $raw $HostEntity "host_ebpf" "dns-cache"))
            $counts["dns-cache"]++
        }
    } catch {
        # DNS cache is optional. ipconfig /displaydns needs elevation, which this feed does not request.
    }

    try {
        $wlan = @(Get-WinEvent -LogName "Microsoft-Windows-WLAN-AutoConfig/Operational" -MaxEvents 20 -ErrorAction Stop)
        foreach ($e in $wlan) {
            $msg = ConvertTo-SafeText $e.Message
            if ($msg.Length -gt 240) { $msg = $msg.Substring(0, 240) }
            $when = $e.TimeCreated.ToString("s")
            $raw = "op=process_wlan kind=wlan-event event_id=$($e.Id) time=$when level=$($e.LevelDisplayName) msg='$msg'"
            $events.Add((New-Event $raw $HostEntity "host_ebpf" "wlan-event"))
            $counts["wlan-event"]++
        }
    } catch {
        Write-Warning ("WLAN event log unavailable: " + $_.Exception.Message)
    }

    # Passive LAN neighbor visibility: only what Windows already has in its neighbor/ARP cache.
    $names = Get-LocalNameMap
    $keepStates = @("Reachable", "Stale", "Delay", "Probe", "Permanent")
    try {
        $neigh = @(Get-NetNeighbor -InterfaceAlias $InterfaceAlias -ErrorAction Stop)
        foreach ($n in $neigh) {
            $state = [string]$n.State
            if ($keepStates -notcontains $state) { continue }
            $ip = [string]$n.IPAddress
            $mac = [string]$n.LinkLayerAddress
            if ($wifiIps -contains $ip) { continue }
            if (Test-NoiseAddress $ip $mac) { continue }
            $fam = if ($ip -match ':') { "ipv6" } else { "ipv4" }
            $scope = ""
            if ($ip -match '^169\.254\.') { $scope = "ipv4-link-local" }
            elseif ($ip -match '^fe80:') { $scope = "ipv6-link-local" }
            $hostName = ""
            $k = $ip.ToLower()
            if ($names.ContainsKey($k)) { $hostName = [string]$names[$k] }
            $raw = "op=lan_neighbor kind=lan-neighbor iface=$InterfaceAlias ssid='$(ConvertTo-SafeText $ssid)' family=$fam ip=$ip mac=$($mac.ToLower()) state=$state scope=$scope hostname='$(ConvertTo-SafeText $hostName)' source=windows-neighbor-cache passive=true"
            $events.Add((New-Event $raw ("lan:" + $ip) "host_ebpf" "lan-neighbor"))
            $counts["lan-neighbor"]++
        }
    } catch {
        Write-Warning ("Neighbor cache unavailable: " + $_.Exception.Message)
    }

    # Visible nearby Wi-Fi networks / BSSIDs from Windows' existing scan results.
    try {
        $aps = @(Get-VisibleNetworks)
        $bssidBySsid = @{}
        foreach ($ap in $aps) {
            if (-not $bssidBySsid.ContainsKey($ap.Ssid)) { $bssidBySsid[$ap.Ssid] = @() }
            $bssidBySsid[$ap.Ssid] += $ap.Bssid
        }
        foreach ($ap in $aps) {
            $flags = Get-ApFlags $ap $wifi.Ssid $wifi.Bssid $bssidBySsid
            $hidden = if ($ap.Ssid) { "false" } else { "true" }
            $connected = if ($wifi.Bssid -and $ap.Bssid -eq $wifi.Bssid.ToLower()) { "true" } else { "false" }
            $raw = "op=wlan_scan kind=wlan-ap ssid='$(ConvertTo-SafeText $ap.Ssid)' hidden=$hidden bssid=$($ap.Bssid) type=$($ap.Type) auth=$($ap.Auth) encryption=$($ap.Enc) signal=$($ap.Signal) radio=$($ap.Radio) band='$($ap.Band)' channel=$($ap.Channel) connected=$connected flags=$flags passive=true"
            $events.Add((New-Event $raw ("wlan-ap:" + $ap.Bssid) "host_ebpf" "wlan-ap"))
            $counts["wlan-ap"]++
        }
    } catch {
        Write-Warning ("Visible Wi-Fi networks unavailable: " + $_.Exception.Message)
    }

    return [pscustomobject]@{ events = $events; counts = $counts }
}

function Score-Events($events, [hashtable]$seen, [hashtable]$tierCounts, [hashtable]$scoredByKind) {
    $scored = 0
    $failed = 0
    $skipped = 0
    foreach ($ev in $events) {
        $key = $ev.kind + "|" + $ev.entity_id + "|" + $ev.raw
        if ($seen.ContainsKey($key)) { $skipped++; continue }
        $seen[$key] = $true
        $bodyObj = [ordered]@{
            raw = $ev.raw
            entity_id = $ev.entity_id
            tenant_id = $ev.tenant_id
            surface = $ev.surface
        }
        $body = $bodyObj | ConvertTo-Json -Compress
        ($ev | ConvertTo-Json -Compress) | Add-Content -LiteralPath $eventsFile -Encoding utf8
        try {
            $resp = Invoke-RestMethod -Method Post -Uri $ScoreUrl -ContentType "application/json" -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 20
            $row = [ordered]@{
                kind = $ev.kind
                entity_id = $ev.entity_id
                raw = $ev.raw
                tier = $resp.tier
                surface = $resp.surface
                event_score = $resp.event_score
                target_id = $resp.target_id
                template_key = $resp.template_key
                latency_ms = $resp.latency_ms
                scored_local = (Get-Date).ToString("s")
            }
            ($row | ConvertTo-Json -Compress) | Add-Content -LiteralPath $resultsFile -Encoding utf8
            $t = [string]$resp.tier
            if (-not $tierCounts.ContainsKey($t)) { $tierCounts[$t] = 0 }
            $tierCounts[$t]++
            if (-not $scoredByKind.ContainsKey($ev.kind)) { $scoredByKind[$ev.kind] = 0 }
            $scoredByKind[$ev.kind]++
            $scored++
        } catch {
            $failed++
            Write-Warning ("score failed: " + $_.Exception.Message)
        }
    }
    return [pscustomobject]@{ scored = $scored; failed = $failed; skipped = $skipped }
}

function Test-StopRequested {
    if (-not $ownsPidFile) { return $false }
    return (Test-Path -LiteralPath $stopFile)
}

$seen = @{}
$tierCounts = @{}
$scoredByKind = @{}
$totalScored = 0
$totalFailed = 0
$totalSkipped = 0
$rounds = 0
$started = Get-Date
$lastCounts = $null
$collectedByKind = @{}
$continuous = ($Watch -and $DurationSeconds -eq 0)

try {
    $health = Invoke-RestMethod -Uri "http://127.0.0.1:8080/healthz" -TimeoutSec 10
    if ($health.status -ne "ok") { throw "Alderson healthz was not ok" }
} catch {
    throw "Alderson is not reachable at http://127.0.0.1:8080/healthz. Start it inside AldersonShadow first. $($_.Exception.Message)"
}

while ($true) {
    if (Test-StopRequested) { break }
    $rounds++
    $batch = Collect-Events
    $lastCounts = $batch.counts
    foreach ($k in @($batch.counts.Keys)) {
        if (-not $collectedByKind.ContainsKey($k)) { $collectedByKind[$k] = 0 }
        $collectedByKind[$k] = [int]$collectedByKind[$k] + [int]$batch.counts[$k]
    }
    $result = Score-Events $batch.events $seen $tierCounts $scoredByKind
    $totalScored += $result.scored
    $totalFailed += $result.failed
    $totalSkipped += $result.skipped
    $nEv = $batch.events.Count
    $nTcp = $batch.counts["wifi-tcp"]
    $nUdp = $batch.counts["wifi-udp"]
    $nLan = $batch.counts["lan-neighbor"]
    $nAp = $batch.counts["wlan-ap"]
    Write-Output ("round={0} collected={1} scored={2} skipped_duplicate={3} failed={4} tcp={5} udp={6} lan_neighbors={7} visible_aps={8}" -f $rounds, $nEv, $result.scored, $result.skipped, $result.failed, $nTcp, $nUdp, $nLan, $nAp)

    if (-not $Watch) { break }
    if (-not $continuous -and ((Get-Date) - $started).TotalSeconds -ge $DurationSeconds) { break }
    $sleepLeft = $IntervalSeconds
    while ($sleepLeft -gt 0) {
        if (Test-StopRequested) { break }
        if (-not $continuous -and ((Get-Date) - $started).TotalSeconds -ge $DurationSeconds) { break }
        Start-Sleep -Seconds 1
        $sleepLeft--
    }
    if (Test-StopRequested) { break }
    if (-not $continuous -and ((Get-Date) - $started).TotalSeconds -ge $DurationSeconds) { break }
}

$mode = "one-shot"
if ($Watch) { if ($continuous) { $mode = "watch-continuous" } else { $mode = "watch-timed" } }

$summary = [ordered]@{
    finished_local = (Get-Date).ToString("s")
    started_local = $started.ToString("s")
    pid = $PID
    mode = $mode
    shadow_mode = "score and log only; nothing is blocked"
    rounds = $rounds
    scored_this_run = $totalScored
    failed_this_run = $totalFailed
    skipped_duplicates_this_run = $totalSkipped
    collected_last_round_by_kind = $lastCounts
    collected_all_rounds_by_kind = $collectedByKind
    scored_this_run_by_kind = $scoredByKind
    tier_counts_this_run = $tierCounts
    results_file = $resultsFile
    events_file = $eventsFile
    score_url = $ScoreUrl
    can_see = @(
        "this PC's own TCP connections and UDP endpoints on the Wi-Fi interface",
        "this PC's WLAN-AutoConfig events and Wi-Fi interface state",
        "devices already in this PC's passive ARP/neighbor table on the Wi-Fi subnet (IP, MAC, state, locally cached hostname)",
        "nearby visible Wi-Fi access points and their SSID, BSSID, authentication and encryption"
    )
    cannot_see = @(
        "other devices' encrypted WPA2/WPA3 Wi-Fi traffic",
        "other devices' internal payloads, DNS lookups, or connections",
        "devices that have not recently communicated with this PC (absent from the neighbor cache)",
        "these need a router mirror/SPAN port, router log export, or a Wazuh/agent feed"
    )
    passive_only = "no packet capture, no Npcap/Wireshark, no monitor mode, no port scans or probes of other devices, no firewall changes"
}
$json = $summary | ConvertTo-Json -Depth 5
$json | Set-Content -LiteralPath $summaryFile -Encoding utf8
$json | Set-Content -LiteralPath $runSummaryFile -Encoding utf8
Write-Output $json

if ($ownsPidFile) {
    if (Test-Path -LiteralPath $pidFile) {
        $owner = ""
        try { $owner = (Get-Content -LiteralPath $pidFile | Select-Object -First 1).Trim() } catch { }
        if ($owner -eq [string]$PID) { Remove-Item -Force -LiteralPath $pidFile }
    }
    if (Test-Path -LiteralPath $stopFile) { Remove-Item -Force -LiteralPath $stopFile }
}
