---
id: INC-YYYYMMDD-NNN
title: "<short title>"
status: monitoring            # investigating | monitoring | closed | closed-still-firing | investigation-failed
severity: critical            # critical | warning | info
category: database            # deploy | config | capacity | dependency | database | network | node | platform | unknown
opened: 2026-12-17T10:02:11Z
rca_posted: 2026-12-17T10:09:40Z
closed: null
alerts: ["MySQLDown", "BackendCannotReachMySQL"]
services: ["mysql", "backend"]
namespaces: ["expense"]
confidence: high              # high | medium | low
model: anthropic.claude-sonnet-5-5
---

# INC-YYYYMMDD-NNN — <short title>

## Summary
## Impact
## Timeline (UTC)
| Time | Event |
| --- | --- |
## Alerts
| Alert | Severity | Namespace | Started | Resolved |
| --- | --- | --- | --- | --- |
## Root cause
## Contributing factors
## Evidence
1. **Claim** — signal ([Grafana Explore](link))

   ```
   the exact query or reference
   ```
## Suggested remediation (not executed)
| # | Action | Command | Risk | Verify |
| --- | --- | --- | --- | --- |
## Prevention / follow-ups
## Confidence and what was not checked
## Related incidents
## Follow-up N — <time>
## Closure

<!-- Written by the AIOps agent from a JSON answer (agent/src/aiops_agent/rca.py renders it), never free-form. -->
