#!/usr/bin/env python3
"""Alderson shadow-mode dashboard viewer with confirmed Stop / Delete controls.

Serves the HTML dashboard and proxies /healthz, /metrics and the tail of
decisions.jsonl so the browser never needs CORS from Alderson.
Binds 127.0.0.1 only.

Control endpoints (POST only, localhost only, confirmation required):
  POST /api/control/stop    body {"confirm": "STOP"}
      Runs the Alderson sidecar stop script. The dashboard keeps running.
  POST /api/control/delete  body {"confirm": "DELETE"}
      Copies the decision logs to the Windows package folder and writes
      Finish-Delete-AldersonShadow.ps1 there. It does NOT unregister the
      distro itself (a WSL distro cannot reliably remove itself while it is
      running, and the dashboard should stay up to show the result). The page
      shows the one Windows command that finishes the removal.

Both endpoints reject GET and other methods, non-loopback peers, non-localhost
Host headers, cross-site requests (Origin / Sec-Fetch-Site), and requests
without the per-start control token that is only embedded in the served page.
"""
import argparse
import glob
import hmac
import ipaddress
import json
import os
import secrets
import shutil
import subprocess
import sys
import threading
import time
import urllib.request
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from zoneinfo import ZoneInfo

HERE = os.path.dirname(os.path.abspath(__file__))
INDEX = os.path.join(HERE, "index.html")
CT = ZoneInfo("America/Chicago")

DISTRO = "AldersonShadow"
PROTECTED_DISTROS = ("Ubuntu", "Debian")
WIN_PKG_DISPLAY = r"%LOCALAPPDATA%\AldersonShadow-pkg"
FINISH_SCRIPT_NAME = "Finish-Delete-AldersonShadow.ps1"


def default_wsl_script(name):
    return os.path.join(os.path.expanduser("~"), "alderson-shadow", "bin", name)


def default_backup_root():
    env = os.environ.get("ALDERSON_WIN_PKG")
    if env:
        return env
    for path in sorted(glob.glob("/mnt/c/Users/*/AppData/Local/AldersonShadow-pkg")):
        user = path.split("/")[4] if len(path.split("/")) > 4 else ""
        if user.lower() not in ("public", "default", "default user", "all users"):
            return path
    return "/mnt/c/Users/<WindowsUser>/AppData/Local/AldersonShadow-pkg"

# Decision fields safe to show. Anything else in a record is dropped.
DECISION_FIELDS = (
    "ts", "tier", "surface", "stratum", "tenant_id", "entity_id", "target_id",
    "template_key", "event_score", "entity_score", "latency_ms", "shadow_mode",
)

FINISH_SCRIPT = r"""# Finish-Delete-AldersonShadow.ps1
# Written by the Alderson Shadow Dashboard Delete button.
# Removes ONLY the dedicated WSL distro "AldersonShadow" and its install folder
# %LOCALAPPDATA%\AldersonShadow. It refuses to touch any other distro, including
# Ubuntu and Debian. Saved decision logs in this folder are kept.
#
# Run from Windows PowerShell:
#   powershell -ExecutionPolicy Bypass -File "%LOCALAPPDATA%\AldersonShadow-pkg\Finish-Delete-AldersonShadow.ps1"

[CmdletBinding()]
param([switch]$Yes)

$ErrorActionPreference = "Stop"
$DistroName = "AldersonShadow"
$Protected = @("Ubuntu", "Debian")
$InstallDir = Join-Path $env:LOCALAPPDATA "AldersonShadow"

if ($DistroName -cne "AldersonShadow" -or $Protected -contains $DistroName) {
    throw "Refusing: this script only removes the AldersonShadow distro."
}
if ((Split-Path -Leaf $InstallDir) -ne "AldersonShadow") {
    throw "Refusing: unexpected install folder $InstallDir"
}

$registered = (wsl.exe --list --quiet) -replace "`0", "" | ForEach-Object { $_.Trim() } | Where-Object { $_ }
Write-Host "Registered WSL distros before: $($registered -join ', ')"

if (-not $Yes) {
    $ans = Read-Host "Remove ONLY the WSL distro '$DistroName' and folder '$InstallDir'? Saved logs in this folder are kept. [y/N]"
    if ($ans -notmatch "^[Yy]$") { Write-Host "Cancelled. Nothing was removed."; exit 0 }
}

if ($registered -contains $DistroName) {
    wsl.exe --terminate $DistroName | Out-Null
    wsl.exe --unregister $DistroName
    if ($LASTEXITCODE -ne 0) { throw "wsl --unregister $DistroName failed (exit $LASTEXITCODE)." }
    Write-Host "Unregistered $DistroName."
} else {
    Write-Host "No WSL distro named $DistroName is registered."
}

if (Test-Path -LiteralPath $InstallDir) {
    Remove-Item -LiteralPath $InstallDir -Recurse -Force
    Write-Host "Deleted $InstallDir."
}

$after = (wsl.exe --list --quiet) -replace "`0", "" | ForEach-Object { $_.Trim() } | Where-Object { $_ }
Write-Host "Registered WSL distros after: $($after -join ', ')"
foreach ($p in $Protected) {
    if (($registered -contains $p) -and -not ($after -contains $p)) {
        Write-Warning "$p is no longer registered. This script does not remove it; check manually."
    }
}
Write-Host "Done. Saved decision logs remain in $PSScriptRoot."
"""



BASELINE_PATH = os.path.join(HERE, "counter-baseline.json")

def file_size(path):
    try:
        return os.path.getsize(path)
    except OSError:
        return 0

def load_baseline():
    try:
        with open(BASELINE_PATH, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}

def save_baseline(data):
    tmp = BASELINE_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f)
    os.replace(tmp, BASELINE_PATH)

def adjusted_health(body):
    try:
        data = json.loads(body)
    except ValueError:
        return body
    if not isinstance(data, dict):
        return body
    base = load_baseline()
    events = data.get("total_events_scored")
    base_events = base.get("total_events_scored")
    if isinstance(events, (int, float)) and isinstance(base_events, (int, float)):
        data["total_events_scored"] = max(0, events - base_events) if events >= base_events else events
    tiers = data.get("tier_counts")
    base_tiers = base.get("tier_counts")
    if isinstance(tiers, dict) and isinstance(base_tiers, dict):
        out = {}
        for k, v in tiers.items():
            b = base_tiers.get(k, 0)
            if isinstance(v, (int, float)) and isinstance(b, (int, float)):
                out[k] = max(0, v - b) if v >= b else v
            else:
                out[k] = v
        data["tier_counts"] = out
    if base:
        data["counters_cleared_at"] = base.get("cleared_at")
    return json.dumps(data)

def clear_counters(upstream, decisions_path, backup_root):
    events = 0
    tiers = {}
    try:
        status, body = fetch(upstream + "/healthz")
        health = json.loads(body)
        if isinstance(health, dict):
            events = health.get("total_events_scored") or 0
            tiers = health.get("tier_counts") or {}
    except Exception as e:
        return {"ok": False, "action": "clear-counters", "error": "Could not read Alderson counters: %s" % e}
    scored = os.path.join(backup_root, "wifi-shadow", "wifi-scored.jsonl")
    baseline = {
        "cleared_at": datetime.now(CT).strftime("%b %d, %Y %I:%M:%S %p CT"),
        "total_events_scored": events,
        "tier_counts": tiers,
        "decisions_offset": file_size(decisions_path),
        "scored_offset": file_size(scored),
    }
    save_baseline(baseline)
    return {
        "ok": True,
        "action": "clear-counters",
        "message": "Counters on this dashboard were cleared. The decision logs were kept, and the shadow feed was not stopped.",
        "cleared_at": baseline["cleared_at"],
    }


def fetch(url, timeout=3.0):
    req = urllib.request.Request(url, headers={"Accept": "*/*"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.status, resp.read().decode("utf-8", "replace")


def upstream_ok(url):
    try:
        status, body = fetch(url + "/healthz", timeout=2.0)
        return status == 200 and json.loads(body).get("status") == "ok"
    except Exception:
        return False


def tail_lines(path, n):
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            block = 65536
            data = b""
            pos = size
            while pos > 0 and data.count(b"\n") <= n:
                step = min(block, pos)
                pos -= step
                f.seek(pos)
                data = f.read(step) + data
        lines = data.decode("utf-8", "replace").splitlines()
        return lines[-n:], size
    except FileNotFoundError:
        return [], 0


def recent_decisions(path, n, offset=0):
    lines, size = tail_lines(path, n)
    if offset and size >= offset:
        try:
            with open(path, "rb") as f:
                f.seek(offset)
                kept = f.read().decode("utf-8", "replace").splitlines()
            lines = kept[-n:]
        except OSError:
            pass
    elif offset and size < offset:
        offset = 0
    out = []
    for line in reversed(lines):
        line = line.strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if not isinstance(rec, dict):
            continue
        out.append({k: rec.get(k) for k in DECISION_FIELDS if k in rec})
    total = 0
    try:
        with open(path, "rb") as f:
            for _ in f:
                total += 1
    except FileNotFoundError:
        pass
    return {"path": path, "total_records": total, "bytes": size, "decisions": out}


def is_loopback(addr):
    try:
        ip = ipaddress.ip_address(addr.split("%", 1)[0])
    except ValueError:
        return False
    if getattr(ip, "ipv4_mapped", None):
        ip = ip.ipv4_mapped
    return ip.is_loopback




# ---- Wi-Fi intelligence -------------------------------------------------
OUI_PATH = os.path.join(HERE, "oui.tsv")
_OUI = None
RAW_KV = None

def load_oui():
    global _OUI
    if _OUI is not None:
        return _OUI
    table = {}
    try:
        with open(OUI_PATH, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.rstrip("\n")
                if "\t" not in line:
                    continue
                prefix, org = line.split("\t", 1)
                table[prefix.upper()] = org
    except OSError:
        table = {}
    _OUI = table
    return table


def normalize_mac(mac):
    if not mac:
        return ""
    hexes = "".join(ch for ch in str(mac).upper() if ch in "0123456789ABCDEF")
    return hexes


def mac_is_local(mac):
    hexes = normalize_mac(mac)
    if len(hexes) < 2:
        return False
    try:
        return bool(int(hexes[1], 16) & 0x2)
    except ValueError:
        return False


def vendor_for_mac(mac):
    hexes = normalize_mac(mac)
    if len(hexes) < 6:
        return ""
    if mac_is_local(hexes):
        return "randomized or locally assigned MAC"
    table = load_oui()
    for n in (9, 7, 6):
        if len(hexes) >= n and hexes[:n] in table:
            org = table[hexes[:n]]
            if org.lower() == "private":
                return "private registration"
            return org
    return "unknown vendor"


def parse_raw(raw):
    import re
    global RAW_KV
    if RAW_KV is None:
        RAW_KV = re.compile(r"(\w+)=('([^']*)'|\"([^\"]*)\"|(\S+))")
    out = {}
    for m in RAW_KV.finditer(raw or ""):
        key = m.group(1)
        val = m.group(3) if m.group(3) is not None else (m.group(4) if m.group(4) is not None else m.group(5))
        out[key] = val
    return out


def read_scored(path, max_bytes=8_000_000, offset=0):
    rows = []
    try:
        size = os.path.getsize(path)
    except OSError:
        return rows, False
    if offset and size < offset:
        offset = 0
    start = max(offset or 0, size - max_bytes if size > max_bytes else 0)
    truncated = start > (offset or 0)
    try:
        with open(path, "rb") as f:
            if start:
                f.seek(start)
                if start > (offset or 0):
                    f.readline()
            data = f.read()
    except OSError:
        return rows, truncated
    text = data.decode("utf-8-sig", "replace")
    for line in text.splitlines():
        line = line.strip().lstrip("\ufeff")
        if not line:
            continue
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if isinstance(rec, dict):
            rows.append(rec)
    return rows, truncated


TIER_RANK = {
    "allow": 0, "allowlisted": 0, "watch": 1, "verify": 2,
    "incident_page": 3, "auto_block": 4,
}


def concern_reason(kind, fields, tier):
    bits = []
    if tier and tier not in ("allow", "allowlisted"):
        bits.append("Alderson tier " + tier)
    flags = fields.get("flags") or ""
    if flags and flags != "none":
        bits.append("flags " + flags)
    if fields.get("hidden") == "true":
        bits.append("hidden SSID")
    auth = (fields.get("auth") or "").lower()
    enc = (fields.get("encryption") or fields.get("cipher") or "").lower()
    if auth.startswith("open"):
        bits.append("open authentication")
    if "wep" in auth or "wep" in enc:
        bits.append("WEP")
    if "tkip" in enc:
        bits.append("TKIP")
    if kind == "lan-neighbor" and fields.get("state"):
        bits.append("neighbor " + fields["state"])
    return "; ".join(bits) if bits else ""


def intelligence(backup_root):
    scored_path = os.path.join(backup_root, "wifi-shadow", "wifi-scored.jsonl")
    base = load_baseline()
    rows, truncated = read_scored(scored_path, offset=int(base.get("scored_offset") or 0))
    by_entity = {}
    order = []
    for rec in rows:
        kind = str(rec.get("kind") or "")
        entity = str(rec.get("entity_id") or "")
        if not entity:
            continue
        fields = parse_raw(str(rec.get("raw") or ""))
        key = entity
        if key not in by_entity:
            by_entity[key] = {
                "entity_id": entity,
                "kind": kind,
                "seen": 0,
                "first_seen": rec.get("scored_local") or "",
                "tiers": {},
                "worst_tier": "allow",
            }
            order.append(key)
        item = by_entity[key]
        item["seen"] += 1
        item["last_seen"] = rec.get("scored_local") or item.get("last_seen") or ""
        item["kind"] = kind or item["kind"]
        tier = str(rec.get("tier") or "")
        item["latest_tier"] = tier
        item["latest_score"] = rec.get("event_score")
        item["tiers"][tier] = item["tiers"].get(tier, 0) + 1
        if TIER_RANK.get(tier, 0) >= TIER_RANK.get(item.get("worst_tier") or "allow", 0):
            item["worst_tier"] = tier or item.get("worst_tier")
        item["fields"] = fields
        item["raw"] = rec.get("raw") or ""

    concerns = []
    aps = []
    neighbors = []
    for key in order:
        item = by_entity[key]
        fields = item.get("fields") or {}
        kind = item.get("kind") or ""
        mac = fields.get("mac") or fields.get("bssid") or ""
        if not mac and entity_mac_from_id(item["entity_id"]):
            mac = entity_mac_from_id(item["entity_id"])
        hostname = fields.get("hostname") or ""
        vendor = vendor_for_mac(mac) if mac else ""
        row = {
            "entity_id": item["entity_id"],
            "kind": kind,
            "hostname": hostname,
            "vendor": vendor,
            "mac": mac.lower() if mac else "",
            "mac_randomized": mac_is_local(mac) if mac else False,
            "ip": fields.get("ip") or "",
            "ssid": fields.get("ssid") or "",
            "hidden": fields.get("hidden") == "true",
            "auth": fields.get("auth") or "",
            "encryption": fields.get("encryption") or fields.get("cipher") or "",
            "signal": fields.get("signal") or "",
            "band": fields.get("band") or "",
            "channel": fields.get("channel") or "",
            "radio": fields.get("radio") or "",
            "connected": fields.get("connected") or "",
            "flags": fields.get("flags") or "",
            "state": fields.get("state") or "",
            "process": fields.get("proc") or "",
            "remote": fields.get("dst") or "",
            "remote_port": fields.get("dport") or "",
            "latest_tier": item.get("latest_tier") or "",
            "worst_tier": item.get("worst_tier") or "",
            "latest_score": item.get("latest_score"),
            "seen": item.get("seen") or 0,
            "first_seen": item.get("first_seen") or "",
            "last_seen": item.get("last_seen") or "",
            "reason": concern_reason(kind, fields, item.get("worst_tier") or ""),
        }
        if kind == "wlan-ap":
            aps.append(row)
        if kind == "lan-neighbor":
            neighbors.append(row)
        worst = row["worst_tier"]
        if worst and worst not in ("allow", "allowlisted"):
            concerns.append(row)

    def sort_key(r):
        return (-TIER_RANK.get(r.get("worst_tier") or "", 0), str(r.get("last_seen") or ""))

    concerns.sort(key=lambda r: (-TIER_RANK.get(r.get("worst_tier") or "", 0), -(r.get("seen") or 0)))
    aps.sort(key=lambda r: (r.get("connected") != "true", r.get("ssid") or "~", r.get("mac") or ""))
    neighbors.sort(key=lambda r: (r.get("ip") or ""))
    return {
        "source": scored_path,
        "records_read": len(rows),
        "truncated": truncated,
        "concerns": concerns,
        "access_points": aps,
        "neighbors": neighbors,
        "note": (
            "Nearby access points are the networks Windows already lists from its own Wi-Fi scan. "
            "That is not a packet capture of devices trying to join a network. "
            "Vendor comes from the IEEE MAC registry. A randomized MAC has no vendor. "
            "Hostname is shown only when Windows already had it in the DNS cache or hosts file."
        ),
        "shadow": shadow_status(backup_root),
    }


def entity_mac_from_id(entity):
    if entity.startswith("wlan-ap:"):
        return entity.split(":", 1)[1]
    return ""


def pid_alive_windows(pid_text):
    # The dashboard runs in WSL. A Windows PID is not visible in /proc.
    # Treat a fresh heartbeat or a pid file plus recent scored rows as the signal,
    # and ask the Windows helper when it is alive.
    return None


def read_text(path):
    try:
        with open(path, "r", encoding="utf-8-sig", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return ""


def shadow_status(backup_root):
    wifi = os.path.join(backup_root, "wifi-shadow")
    helper_beat = os.path.join(wifi, "shadow-control-helper.heartbeat")
    feed_pid = read_text(os.path.join(wifi, "feed.pid"))
    helper_pid = read_text(os.path.join(wifi, "shadow-control-helper.pid"))
    helper_alive = False
    try:
        age = time.time() - os.path.getmtime(helper_beat)
        helper_alive = age < 20
    except OSError:
        helper_alive = False
    feed_state = read_text(os.path.join(wifi, "feed.state"))
    running = feed_state == "running"
    return {
        "feed_running": running,
        "feed_pid": feed_pid,
        "helper_alive": helper_alive,
        "helper_pid": helper_pid,
        "feed_state": feed_state or "unknown",
    }


def write_json_atomic(path, obj):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f)
    os.replace(tmp, path)


def request_shadow(backup_root, action):
    wifi = os.path.join(backup_root, "wifi-shadow")
    os.makedirs(wifi, exist_ok=True)
    req_id = secrets.token_hex(8)
    req_path = os.path.join(wifi, "shadow-control-request.json")
    res_path = os.path.join(wifi, "shadow-control-result.json")
    try:
        if os.path.exists(res_path):
            os.remove(res_path)
    except OSError:
        pass
    write_json_atomic(req_path, {"id": req_id, "action": action, "requested_local": datetime.now(CT).isoformat()})
    deadline = time.time() + 15
    while time.time() < deadline:
        try:
            with open(res_path, "r", encoding="utf-8-sig") as f:
                result = json.load(f)
            if isinstance(result, dict) and result.get("id") == req_id:
                result["shadow"] = shadow_status(backup_root)
                return result
        except (OSError, ValueError):
            pass
        time.sleep(0.4)
    status = shadow_status(backup_root)
    return {
        "ok": False,
        "action": action,
        "error": (
            "The Windows shadow-control helper did not answer. "
            "Start it with: powershell -ExecutionPolicy Bypass -File "
            "\"%LOCALAPPDATA%\\\\AldersonShadow-pkg\\\\Watch-AldersonShadowControl.ps1\""
        ),
        "shadow": status,
    }


class Handler(BaseHTTPRequestHandler):
    server_version = "AldersonDashboard/1.2"
    upstream = "http://127.0.0.1:8080"
    decisions_path = ""
    recent = 50
    stop_script = default_wsl_script("stop.sh")
    backup_root = default_backup_root()
    control_token = ""
    control_lock = threading.Lock()
    last_action = None

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), fmt % args))

    def send(self, code, body, ctype, extra=None):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Content-Security-Policy",
                         "default-src 'self'; script-src 'self' 'unsafe-inline'; "
                         "style-src 'self' 'unsafe-inline'; connect-src 'self'; "
                         "frame-ancestors 'none'; form-action 'none'")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def send_json(self, code, obj, extra=None):
        self.send(code, json.dumps(obj), "application/json; charset=utf-8", extra)

    # ---- locality checks -------------------------------------------------
    def host_ok(self):
        host = (self.headers.get("Host") or "").strip().lower()
        port = self.server.server_address[1]
        allowed = {"127.0.0.1:%d" % port, "localhost:%d" % port, "[::1]:%d" % port}
        if port == 80:
            allowed |= {"127.0.0.1", "localhost", "[::1]"}
        return host in allowed

    def local_request_ok(self):
        return is_loopback(self.client_address[0]) and self.host_ok()

    def do_GET(self):
        if not self.local_request_ok():
            self.send(403, "forbidden: localhost only", "text/plain")
            return
        path = self.path.split("?", 1)[0]
        if path.startswith("/api/control/"):
            # Control actions are never performed by GET (blocks cross-site links/images).
            self.send_json(405, {"error": "control actions require POST with confirmation"},
                           {"Allow": "POST"})
            return
        if path in ("/", "/index.html"):
            try:
                with open(INDEX, "r", encoding="utf-8") as f:
                    html = f.read()
            except OSError as e:
                self.send(500, "dashboard file missing: %s" % e, "text/plain")
                return
            self.send(200, html.replace("__CONTROL_TOKEN__", self.control_token),
                      "text/html; charset=utf-8")
            return
        if path == "/api/healthz":
            try:
                status, body = fetch(self.upstream + "/healthz")
                if status == 200:
                    body = adjusted_health(body)
                self.send(status, body, "application/json; charset=utf-8")
            except Exception as e:
                self.send_json(502, {"error": "alderson unreachable", "detail": str(e)})
            return
        if path == "/api/metrics":
            try:
                status, body = fetch(self.upstream + "/metrics")
                self.send(status, body, "text/plain; version=0.0.4; charset=utf-8")
            except Exception as e:
                self.send(502, "alderson unreachable: %s" % e, "text/plain")
            return
        if path == "/api/decisions":
            n = self.recent
            if "?" in self.path:
                for part in self.path.split("?", 1)[1].split("&"):
                    if part.startswith("n="):
                        try:
                            n = max(1, min(500, int(part[2:])))
                        except ValueError:
                            pass
            try:
                base = load_baseline()
                offset = int(base.get("decisions_offset") or 0)
                payload = recent_decisions(self.decisions_path, n, offset)
                if offset:
                    payload["total_records"] = len(payload.get("decisions") or [])
                    # Count records after the clear, not only the displayed tail.
                    try:
                        with open(self.decisions_path, "rb") as f:
                            size = f.seek(0, os.SEEK_END)
                            if size >= offset:
                                f.seek(offset)
                                payload["total_records"] = sum(1 for line in f if line.strip())
                    except OSError:
                        pass
                self.send_json(200, payload)
            except Exception as e:
                self.send_json(500, {"error": str(e)})
            return
        if path == "/api/viewer":
            self.send_json(200, {
                "viewer": "alderson-dashboard",
                "version": "1.2",
                "upstream": self.upstream,
                "decisions_path": self.decisions_path,
                "bind": "%s:%d" % self.server.server_address[:2],
                "controls": [
                    "POST /api/control/stop", "POST /api/control/delete",
                    "POST /api/control/start", "POST /api/control/start-shadow",
                    "POST /api/control/stop-shadow",
                ],
            })
            return
        if path == "/api/intel":
            try:
                self.send_json(200, intelligence(self.backup_root))
            except Exception as e:
                self.send_json(500, {"error": str(e)})
            return
        if path == "/api/control-status":
            self.send_json(200, {
                "alderson_healthy": upstream_ok(self.upstream),
                "last_action": Handler.last_action,
            })
            return
        self.send(404, "not found", "text/plain")

    do_HEAD = do_GET

    # ---- control endpoints ----------------------------------------------
    def control_guard(self):
        """Return None if the request may proceed, else (code, message)."""
        if not self.local_request_ok():
            return 403, "forbidden: localhost only"
        origin = self.headers.get("Origin")
        if origin is not None:
            port = self.server.server_address[1]
            if origin.strip().lower() not in ("http://127.0.0.1:%d" % port,
                                              "http://localhost:%d" % port,
                                              "http://[::1]:%d" % port):
                return 403, "forbidden: cross-site request"
        sfs = (self.headers.get("Sec-Fetch-Site") or "").strip().lower()
        if sfs and sfs not in ("same-origin", "none"):
            return 403, "forbidden: cross-site request"
        token = self.headers.get("X-Alderson-Control") or ""
        if not token or not hmac.compare_digest(token, self.control_token):
            return 403, "forbidden: missing or invalid control token"
        ctype = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        if ctype != "application/json":
            return 415, "Content-Type must be application/json"
        return None

    def read_json_body(self):
        try:
            length = int(self.headers.get("Content-Length") or "0")
        except ValueError:
            return None
        if length <= 0 or length > 4096:
            return None
        try:
            obj = json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return None
        return obj if isinstance(obj, dict) else None

    def do_POST(self):
        path = self.path.split("?", 1)[0]
        if path not in ("/api/control/stop", "/api/control/delete", "/api/control/start",
                        "/api/control/start-shadow", "/api/control/stop-shadow",
                        "/api/control/clear-counters"):
            if not self.local_request_ok():
                self.send(403, "forbidden: localhost only", "text/plain")
                return
            self.send(404 if path.startswith("/api/") else 405, "not found", "text/plain")
            return
        guard = self.control_guard()
        if guard:
            self.send_json(guard[0], {"ok": False, "error": guard[1]})
            return
        body = self.read_json_body()
        action = path.rsplit("/", 1)[1]
        expected = {"stop": "STOP", "delete": "DELETE", "start": "START",
                    "start-shadow": "START", "stop-shadow": "STOP",
                    "clear-counters": "CLEAR"}[action]
        if not body or body.get("confirm") != expected:
            self.send_json(400, {"ok": False, "error": "confirmation required: send {\"confirm\": \"%s\"}" % expected})
            return
        if not Handler.control_lock.acquire(blocking=False):
            self.send_json(409, {"ok": False, "error": "another control action is in progress"})
            return
        try:
            if action == "stop":
                result = self.do_stop()
            elif action == "delete":
                result = self.do_delete()
            elif action == "start":
                result = self.do_start()
            elif action == "start-shadow":
                result = request_shadow(self.backup_root, "start-shadow")
                result.setdefault("action", "start-shadow")
            elif action == "clear-counters":
                result = clear_counters(self.upstream, self.decisions_path, self.backup_root)
            else:
                result = request_shadow(self.backup_root, "stop-shadow")
                result.setdefault("action", "stop-shadow")
        except Exception as e:
            result = {"ok": False, "action": action, "error": str(e)}
        finally:
            Handler.control_lock.release()
        result["at_ct"] = datetime.now(CT).strftime("%b %d, %Y %I:%M:%S %p CT")
        Handler.last_action = result
        self.send_json(200 if result.get("ok") else 500, result)

    def reject_other(self):
        path = self.path.split("?", 1)[0]
        if path.startswith("/api/control/"):
            if not self.local_request_ok():
                self.send(403, "forbidden: localhost only", "text/plain")
                return
            self.send_json(405, {"error": "control actions require POST with confirmation"}, {"Allow": "POST"})
            return
        self.send(405, "method not allowed", "text/plain")

    do_PUT = do_DELETE = do_PATCH = reject_other

    def do_OPTIONS(self):
        # No CORS is offered, so cross-site preflights fail.
        self.send(405, "method not allowed", "text/plain")

    def do_stop(self):
        was_up = upstream_ok(self.upstream)
        script = self.stop_script
        if not os.path.isfile(script):
            return {"ok": False, "action": "stop", "error": "stop script not found: %s" % script,
                    "alderson_healthy": was_up}
        proc = subprocess.run(["bash", script], capture_output=True, text=True, timeout=30,
                              stdin=subprocess.DEVNULL)
        out = (proc.stdout + proc.stderr).strip()
        healthy = True
        for _ in range(20):
            healthy = upstream_ok(self.upstream)
            if not healthy:
                break
            time.sleep(0.25)
        ok = proc.returncode == 0 and not healthy
        msg = ("Alderson is stopped. The dashboard is still running." if ok else
               "Stop did not complete as expected; see output.")
        if not was_up and not healthy:
            ok = proc.returncode == 0
            msg = "Alderson was already stopped. The dashboard is still running."
        return {"ok": ok, "action": "stop", "message": msg, "was_running": was_up,
                "alderson_healthy": healthy, "exit_code": proc.returncode, "output": out[-2000:],
                "restart_hint": "To start Alderson again: wsl -d AldersonShadow -- ~/alderson-shadow/bin/start.sh"}


    def do_start(self):
        was_up = upstream_ok(self.upstream)
        if was_up:
            return {"ok": True, "action": "start", "message": "Alderson is already running.",
                    "alderson_healthy": True}
        script = getattr(self, "start_script", default_wsl_script("start.sh"))
        if not os.path.isfile(script):
            return {"ok": False, "action": "start", "error": "start script not found: %s" % script,
                    "alderson_healthy": False}
        proc = subprocess.run(["bash", script], capture_output=True, text=True, timeout=45,
                              stdin=subprocess.DEVNULL)
        out = (proc.stdout + proc.stderr).strip()
        healthy = False
        for _ in range(40):
            healthy = upstream_ok(self.upstream)
            if healthy:
                break
            time.sleep(0.25)
        ok = proc.returncode == 0 and healthy
        msg = "Alderson is running again in shadow mode." if ok else "Start did not complete as expected; see output."
        return {"ok": ok, "action": "start", "message": msg, "was_running": was_up,
                "alderson_healthy": healthy, "exit_code": proc.returncode, "output": out[-2000:]}

    def do_delete(self):
        root = self.backup_root
        parent = os.path.dirname(root.rstrip("/")) or "/"
        if not os.path.isdir(root):
            if os.path.isdir(parent):
                os.makedirs(root, exist_ok=True)
            else:
                return {"ok": False, "action": "delete",
                        "error": "Windows package folder is not reachable at %s; nothing was changed." % root}
        stamp = datetime.now(CT).strftime("%Y%m%d-%H%M%S")
        saved_dir = os.path.join(root, "saved-decisions-" + stamp)
        os.makedirs(saved_dir, exist_ok=False)
        saved = []
        src_dir = os.path.dirname(os.path.abspath(self.decisions_path))
        if os.path.isdir(src_dir):
            for name in sorted(os.listdir(src_dir)):
                src = os.path.join(src_dir, name)
                if os.path.isfile(src):
                    shutil.copy2(src, os.path.join(saved_dir, name))
                    saved.append(name)
        wifi_src = os.path.join(root, "wifi-shadow")
        wifi_saved = []
        if os.path.isdir(wifi_src):
            dst = os.path.join(saved_dir, "wifi-shadow")
            os.makedirs(dst, exist_ok=True)
            for name in sorted(os.listdir(wifi_src)):
                src = os.path.join(wifi_src, name)
                if os.path.isfile(src) and name.endswith((".jsonl", ".json")):
                    shutil.copy2(src, os.path.join(dst, name))
                    wifi_saved.append("wifi-shadow/" + name)
        script_path = os.path.join(root, FINISH_SCRIPT_NAME)
        with open(script_path, "w", encoding="utf-8", newline="\r\n") as f:
            f.write(FINISH_SCRIPT)
        with open(os.path.join(saved_dir, "SAVED-BY-DELETE-BUTTON.txt"), "w", encoding="utf-8") as f:
            f.write("Decision logs saved by the Alderson Shadow Dashboard Delete button on %s.\n"
                    "Source: %s\nFiles: %s\n"
                    "The AldersonShadow distro is removed only when the finish command is run on Windows.\n"
                    % (datetime.now(CT).isoformat(), src_dir, ", ".join(saved + wifi_saved) or "(none)"))
        command = ('powershell -ExecutionPolicy Bypass -File "%s\\%s"'
                   % (WIN_PKG_DISPLAY, FINISH_SCRIPT_NAME))
        return {
            "ok": True, "action": "delete",
            "message": "Decision logs saved. The AldersonShadow distro has NOT been removed yet.",
            "saved_dir_windows": "%s\\%s" % (WIN_PKG_DISPLAY, os.path.basename(saved_dir)),
            "saved_files": saved + wifi_saved,
            "finish_script_windows": "%s\\%s" % (WIN_PKG_DISPLAY, FINISH_SCRIPT_NAME),
            "finish_command": command,
            "removes_only": DISTRO,
            "never_touches": list(PROTECTED_DISTROS),
            "alderson_healthy": upstream_ok(self.upstream),
        }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8081)
    ap.add_argument("--upstream", default="http://127.0.0.1:8080")
    ap.add_argument("--decisions", required=True)
    ap.add_argument("--recent", type=int, default=50)
    ap.add_argument("--stop-script", default=default_wsl_script("stop.sh"))
    ap.add_argument("--start-script", default=default_wsl_script("start.sh"))
    ap.add_argument("--backup-root", default=default_backup_root())
    a = ap.parse_args()
    if a.host not in ("127.0.0.1", "localhost", "::1"):
        sys.exit("refusing to bind %s: localhost only" % a.host)
    Handler.upstream = a.upstream.rstrip("/")
    Handler.decisions_path = a.decisions
    Handler.recent = a.recent
    Handler.stop_script = a.stop_script
    Handler.start_script = a.start_script
    Handler.backup_root = a.backup_root
    Handler.control_token = secrets.token_hex(24)
    srv = ThreadingHTTPServer((a.host, a.port), Handler)
    srv.daemon_threads = True
    print("dashboard listening on http://%s:%d (upstream %s)" % (a.host, a.port, Handler.upstream), flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
