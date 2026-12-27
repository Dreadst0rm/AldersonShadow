# AldersonShadow

Disposable **Windows + WSL 2** packaging for evaluating [**Alderson**](https://github.com/divergentlabsxyz/alderson) — the self-hosted CPU streaming telemetry classifier from [Divergent Labs](https://github.com/divergentlabsxyz) ([model on Hugging Face](https://huggingface.co/divergentlabs/alderson)).

This repository is a **first draft** for one-time, local evaluation. It follows publisher guidance: run in **shadow mode** first (score and log only; never block or change traffic). It is not production inline enforcement.

This repo **does not** vendor ONNX model weights or the upstream Alderson runtime source. `wsl/setup.sh` downloads them from GitHub and Hugging Face when you install inside WSL.

## Purpose

- Stand up Alderson in an isolated WSL 2 distro named **`AldersonShadow`**, bound to **`127.0.0.1:8080`** only (the sidecar has no built-in authentication).
- Optionally drive **localhost-only** telemetry from this PC’s Wi‑Fi metadata via a PowerShell shadow feed.
- View health, metrics, and decisions in a **localhost HTML dashboard** at **`http://127.0.0.1:8081/`**.

When evaluation is done, scripts help you stop the sidecar, save decision logs to `%LOCALAPPDATA%\AldersonShadow-pkg\`, and remove **only** the `AldersonShadow` distro without touching other WSL installations (for example Ubuntu or Debian).

## Architecture

```mermaid
flowchart LR
  subgraph Windows["Windows (this PC)"]
    Browser["Browser\n127.0.0.1:8081"]
    DashPy["dashboard/server.py"]
    FeedPS["feed/*.ps1"]
    HelperPS["Watch-AldersonShadowControl.ps1"]
    WinPkg["%LOCALAPPDATA%\\AldersonShadow-pkg"]
  end
  subgraph WSL["WSL 2: AldersonShadow"]
  Alderson["Alderson Python runtime\n127.0.0.1:8080"]
    Decisions["~/alderson-shadow/decisions/decisions.jsonl"]
  end
  Browser --> DashPy
  DashPy -->|"proxy /healthz, /metrics, decisions tail"| Alderson
  DashPy -->|"POST control (token + confirm)"| Alderson
  FeedPS -->|"POST /v1/score (localhost)"| Alderson
  HelperPS --> WinPkg
  DashPy -->|"shadow start/stop request files"| WinPkg
  HelperPS --> FeedPS
  Alderson --> Decisions
```

| Component | Role |
|-----------|------|
| `windows/New-AldersonWslDistro.ps1` | Import a rootfs as the dedicated `AldersonShadow` distro and run `wsl/setup.sh`. |
| `wsl/*.sh` | Install, start, stop, health-check, score samples, and teardown inside WSL. |
| `wsl/hooks-shadow.json` | Log every decision tier to local JSONL; no outbound webhooks. |
| `dashboard/server.py` + `dashboard/index.html` | Local dashboard UI and API; proxies Alderson; confirmed instance controls. |
| `feed/Start-AldersonWifiShadowFeed.ps1` | Passive Wi‑Fi/LAN metadata collector posting to Alderson on localhost. |
| `dashboard/Watch-AldersonShadowControl.ps1` | Windows helper for dashboard Start/Stop Wi‑Fi feed buttons. |
| `dashboard/oui.tsv` | Public IEEE OUI registry for vendor labels in the dashboard (not live network data). |

### Runtime notes

- The shipped Python ONNX path uses **CPU only** (`CPUExecutionProvider`).
- The decision field **`shadow_mode`** refers to optional **`--shadow-warmup`** calibration warm-up, **not** whether traffic is blocked. See [`docs/SHADOW-MODE.md`](docs/SHADOW-MODE.md).

## Repository layout

```
dashboard/     Localhost dashboard (Python server, HTML, OUI table, Windows control helper)
feed/          Windows PowerShell shadow feed (start/stop)
wsl/           Install/run/teardown scripts and shadow hooks config
windows/       Create/remove the AldersonShadow WSL distro from Windows
docs/          Shadow mode notes and dashboard screenshot preview
samples/       Generic benign scoring example (no real network data)
```

## Getting started (outline)

1. **Clone** this repository on the Windows evaluation PC.
2. **Create the distro** (you supply a compatible WSL rootfs tarball):

   ```powershell
   .\windows\New-AldersonWslDistro.ps1 -RootfsTar C:\path\to\ubuntu-rootfs.tar
   ```

3. **Start Alderson** inside WSL:

   ```bash
   wsl -d AldersonShadow -- ~/alderson-shadow/bin/start.sh
   wsl -d AldersonShadow -- ~/alderson-shadow/bin/healthcheck.sh
   ```

4. **Copy Windows helpers** into the package folder the dashboard expects (once per machine):

   ```powershell
   $pkg = Join-Path $env:LOCALAPPDATA 'AldersonShadow-pkg'
   New-Item -ItemType Directory -Force -Path $pkg | Out-Null
   Copy-Item .\feed\*.ps1, .\dashboard\Watch-AldersonShadowControl.ps1 -Destination $pkg
   ```

5. **Run the dashboard** from WSL (paths are examples; adjust to your clone):

   ```bash
   wsl -d AldersonShadow -- python3 /mnt/c/path/to/AldersonShadow/dashboard/server.py \
     --decisions ~/alderson-shadow/decisions/decisions.jsonl
   ```

6. Open **`http://127.0.0.1:8081/`** in a browser on the same PC.

7. In a second PowerShell window, start the **shadow control helper** (needed for dashboard feed buttons):

   ```powershell
   powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\AldersonShadow-pkg\Watch-AldersonShadowControl.ps1"
   ```

Details for shadow mode behavior are in [`docs/SHADOW-MODE.md`](docs/SHADOW-MODE.md). A UI preview (sanitized screenshot) is in [`docs/dashboard.png`](docs/dashboard.png).

## Alderson Shadow Dashboard (design)

Dark single-page UI titled **Alderson Shadow Dashboard**, served only on localhost.

### Top of page

- **Status cards** (first row): overall status (for example **Status ok**), backend, precision, events scored, latency, active entities, throughput.
- Header **“Save to HTML report”** downloads an offline snapshot of the current dashboard view (no server write; does not change feeds or instance state).
- Header control **“How to use this dashboard”** toggles instructions (hidden by default).

### Main sections (in order)

1. **Decision tiers** and **Runtime details** — summary of classifier output and sidecar runtime.
2. **Shadow feed panel** — actions:
   - **Start Wi‑Fi feed** / **Stop Wi‑Fi feed** — start or stop the Windows Wi‑Fi shadow feed (via the control helper). Stopping the feed does not stop Alderson.
   - **Clear counters** — resets displayed counts from a baseline; does **not** delete `decisions.jsonl` or stop the feed.
   - To start or stop the Alderson scoring engine, use **Instance controls** (below).
3. **Concerns** — table of notable entities (tier, kind, hostname, vendor, MAC/BSSID, IP/SSID, why it stands out, score, seen / last seen).
4. **Nearby access points** — passive Windows Wi‑Fi scan results (visible BSSIDs), **not** packet capture of join attempts.
5. **Devices seen on the Wi‑Fi** — passive neighbor/ARP table entries on the Wi‑Fi interface.
6. **Recent decisions** — tail of `decisions.jsonl` (sanitized field allowlist server-side).
7. **Metrics summary** — proxied Prometheus text from Alderson.
8. **Instance controls** — **Start Alderson instance**, **Stop Alderson instance**, **Delete AldersonShadow instance** (stop and delete require typed confirmation; start does not).

### Security model for controls

- Control actions are **POST only**, **localhost only**, and require:
  - the per-server **control token** embedded in the served HTML (`X-Alderson-Control` header), and
  - a JSON body with exact confirmation strings (`STOP`, `DELETE`, `START`, `CLEAR`, etc.).
- Cross-site requests are rejected (`Origin` / `Sec-Fetch-Site` checks).

## Shadow feeds (Windows)

The **Wi‑Fi shadow feed** (`feed/Start-AldersonWifiShadowFeed.ps1`) collects **this PC’s** read-only metadata and POSTs events to `http://127.0.0.1:8080/v1/score`.

Default identifiers (override with parameters):

| Parameter | Default | Meaning |
|-----------|---------|---------|
| `TenantId` | `alderson-wifi-shadow` | Tenant label in scored events |
| `HostEntity` | `host:eval-pc` | Entity id for host-scoped events |

### Event kinds

| Kind | Source (passive) |
|------|------------------|
| `wlan-interface` | `netsh wlan show interfaces` |
| `wifi-tcp` | This PC’s TCP connections on the Wi‑Fi IPv4 address |
| `wifi-udp` | This PC’s UDP endpoints on the Wi‑Fi IPv4 address |
| `dns-cache` | Local DNS client cache (no new lookups) |
| `wlan-event` | Recent WLAN-AutoConfig operational events |
| `lan-neighbor` | `Get-NetNeighbor` on the Wi‑Fi interface (no probes sent) |
| `wlan-ap` | Nearby networks from Windows scan cache (`netsh wlan show networks mode=bssid`) |

### What the feed does **not** do

- No packet capture, Npcap/Wireshark, or monitor mode.
- No visibility into other devices’ encrypted WPA2/WPA3 payloads.
- No port scans, pings, or firewall changes.
- No blocking or altering connections — Alderson only scores and logs.

Vendor names in the dashboard come from the public **`dashboard/oui.tsv`** (IEEE OUI). Randomized MACs are labeled as such. Hostnames appear only if already in the local DNS cache or hosts file.

`dashboard/Watch-AldersonShadowControl.ps1` watches request files under `%LOCALAPPDATA%\AldersonShadow-pkg\wifi-shadow\` so the dashboard (running in WSL) can ask Windows to start or stop the continuous feed.

## Privacy and data handling

- Intended for **local evaluation only**. Do not commit real decision logs, feed JSONL output, tokens, or captures to this repository.
- `.gitignore` excludes common local artifact patterns.
- Before publishing changes, search for machine-specific paths, SSIDs, BSSIDs, MAC addresses, and LAN IPs.

## Teardown

- **Stop** sidecar: dashboard **Stop** button or `wsl/setup.sh`’s companion `stop.sh`.
- **Delete** instance: dashboard **Delete** saves logs under `%LOCALAPPDATA%\AldersonShadow-pkg\` and writes a finish script; run the displayed PowerShell command to unregister **only** `AldersonShadow`.
- **Remove distro from Windows**: `windows/Remove-AldersonWslDistro.ps1`.

## Upstream references

- Runtime: [github.com/divergentlabsxyz/alderson](https://github.com/divergentlabsxyz/alderson)
- Model: [huggingface.co/divergentlabs/alderson](https://huggingface.co/divergentlabs/alderson)

## License

Scripts and docs in this repository are provided as-is for evaluation packaging. Alderson itself and the model weights remain under their upstream licenses.