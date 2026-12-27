# Shadow mode notes

- Publisher guidance (README and model card): "Research preview... Run it in shadow mode before enabling inline blocking on production traffic."
- In this package, shadow mode means: score events you supply, write every decision to `decisions/decisions.jsonl`, and never block or alter traffic.
- Not configured: Envoy, `/v1/envoy/ext_authz` callers, gRPC :50051, webhooks, Slack, PagerDuty, SIEM forwarding.
- Bind address: 127.0.0.1 only. The sidecar has no authentication.
- Input: files you supply (`score-file.sh`) or localhost POST to `/v1/score`. No packet capture, no LAN sniffing, no access to client networks.
- The `shadow_mode` field in decisions refers to the optional `--shadow-warmup` calibration warm-up, not to whether traffic is blocked.

## Dashboard controls (localhost UI)

The dashboard separates two layers:

- **Shadow feed** — **Start Wi‑Fi feed** / **Stop Wi‑Fi feed** ask the Windows control helper to run or stop the passive Wi‑Fi metadata feed. **Clear counters** only resets displayed totals.
- **Instance controls** — **Start Alderson instance** / **Stop Alderson instance** / **Delete AldersonShadow instance** manage the Alderson sidecar in WSL (`127.0.0.1:8080`). Stop and delete require confirmation in the UI.

All of these actions score and log only in this package; none block or change network traffic.

**Save to HTML report** (header button) saves what the dashboard is showing at that moment as a standalone HTML file in the browser (`alderson-shadow-report-YYYYMMDD-HHMM.html`). The file embeds styles, omits control buttons and the per-start control token, and does not start, stop, or reset anything on the live instance.
