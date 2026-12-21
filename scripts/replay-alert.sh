#!/usr/bin/env bash
# Posts a saved Alertmanager webhook payload to the AIOps agent, for quick tests without breaking anything.
#   scripts/replay-alert.sh agent/tests/fixtures/mysql-down.json
# It port-forwards svc/aiops-agent to 127.0.0.1:18080, reads the bearer token from Secret aiops-agent
# (never printed) and gives the alerts a fresh startsAt/fingerprint so the agent treats them as new.
# The agent then opens a real incident (Slack message, Bedrock investigation, commit to the incidents
# repo): the RCA will say it found no evidence, which is the expected result for a replay.
set -euo pipefail
f="${1:?usage: scripts/replay-alert.sh <payload.json>}"
command -v jq >/dev/null || { echo "needs jq" >&2; exit 2; }

kubectl -n monitoring port-forward svc/aiops-agent 18080:8080 >/dev/null 2>&1 &
pf=$!
trap 'kill $pf 2>/dev/null' EXIT
sleep 2

token="$(kubectl -n monitoring get secret aiops-agent -o jsonpath='{.data.webhook-token}' | base64 -d)"
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
suffix="$(date +%s)"
jq --arg now "$now" --arg s "$suffix" \
  '.alerts |= map(.startsAt = $now | .fingerprint = (.fingerprint + "-" + $s) | .labels.replay = "true")' "$f" |
  curl -sS -X POST http://127.0.0.1:18080/alertmanager \
    -H "Authorization: Bearer $token" -H 'Content-Type: application/json' --data-binary @-
echo
