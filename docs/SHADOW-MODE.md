# Shadow mode notes

- Publisher guidance (README and model card): "Research preview... Run it in shadow mode before enabling inline blocking on production traffic."
- In this package, shadow mode means: score events you supply, write every decision to `decisions/decisions.jsonl`, and never block or alter traffic.
- Not configured: Envoy, `/v1/envoy/ext_authz` callers, gRPC :50051, webhooks, Slack, PagerDuty, SIEM forwarding.
- Bind address: 127.0.0.1 only. The sidecar has no authentication.
- Input: files you supply (`score-file.sh`) or localhost POST to `/v1/score`. No packet capture, no LAN sniffing, no access to client networks.
- The `shadow_mode` field in decisions refers to the optional `--shadow-warmup` calibration warm-up, not to whether traffic is blocked.
