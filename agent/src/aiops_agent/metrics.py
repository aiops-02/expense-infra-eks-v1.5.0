"""Self-observability (spec §9)."""

from prometheus_client import Counter, Gauge, Histogram

ALERTS_RECEIVED = Counter("aiops_alerts_received_total", "Alerts received from Alertmanager", ["status"])
INCIDENTS = Counter("aiops_incidents_total", "Incident state transitions", ["state"])
ACTIVE_INCIDENTS = Gauge("aiops_active_incidents", "Incidents not yet closed")
INVESTIGATION_DURATION = Histogram(
    "aiops_investigation_duration_seconds",
    "Wall time of one investigation (initial or follow-up)",
    buckets=(15, 30, 60, 120, 180, 300, 450, 600, 900),
)
INVESTIGATIONS = Counter("aiops_investigations_total", "Investigations by result", ["result"])
TOOL_CALLS = Counter("aiops_tool_calls_total", "Tool calls by tool and result", ["tool", "result"])
BEDROCK_TOKENS = Counter("aiops_bedrock_tokens_total", "Bedrock tokens", ["model", "type"])
BEDROCK_REFUSALS = Counter("aiops_bedrock_refusals_total", "Refusals by category", ["category"])
SLACK_ERRORS = Counter("aiops_slack_errors_total", "Slack posts that failed after retries")
GITHUB_ERRORS = Counter("aiops_github_errors_total", "GitHub writes that failed after retries")
BUDGET_EXHAUSTED = Gauge("aiops_daily_budget_exhausted", "1 when today's token budget is spent")
BEDROCK_READY = Gauge("aiops_bedrock_ready", "1 when the Bedrock credential self-test passed")
