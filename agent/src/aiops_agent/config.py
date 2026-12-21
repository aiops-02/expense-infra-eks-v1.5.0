"""Settings from the environment (Deployment env + Secret files). Prefix AIOPS_."""

from __future__ import annotations

from functools import lru_cache
from pathlib import Path

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_prefix="AIOPS_", extra="ignore")

    # ---- Incident lifecycle (spec §4)
    group_wait_seconds: int = 120
    watch_minutes: int = 60
    max_incident_hours: int = 6
    max_concurrent_investigations: int = 2
    split_confidence: float = 0.7
    tick_seconds: float = 5.0

    # ---- Bedrock (spec §6.1)
    aws_region: str = "us-east-1"
    # runtime = bedrock-runtime InvokeModel through a cross-region inference profile (global./us. model IDs);
    # mantle = the bedrock-mantle Messages endpoint (plain anthropic. model IDs, in-region).
    bedrock_api: str = "runtime"
    bedrock_model_id: str = "global.anthropic.claude-sonnet-5-5"
    bedrock_fallback_model_id: str = ""  # empty = no refusal fallback
    bedrock_base_url: str = ""  # empty = the SDK's default endpoint for bedrock_api
    effort: str = "medium"
    max_tokens: int = 32000

    # ---- Limits (spec §6.2, §5.6)
    max_tool_calls: int = 40
    max_wall_seconds: int = 600
    max_input_tokens_per_investigation: int = 600_000
    daily_token_budget: int = 5_000_000
    tool_result_max_chars: int = 20_000
    redact_emails: bool = True

    # ---- In-cluster backends (read-only)
    prometheus_url: str = "http://kps-prometheus.monitoring.svc:9090"
    alertmanager_url: str = "http://kps-alertmanager.monitoring.svc:9093"
    loki_url: str = "http://loki.monitoring.svc:3100"
    tempo_url: str = "http://tempo.monitoring.svc:3200"
    grafana_url: str = "http://grafana.monitoring.svc"
    grafana_public_url: str = "https://grafana.example.com"  # links in RCAs
    kube_api_url: str = "https://kubernetes.default.svc"
    kube_token_file: str = "/var/run/secrets/kubernetes.io/serviceaccount/token"
    kube_ca_file: str = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"

    # ---- GitHub
    github_api_url: str = "https://api.github.com"
    slack_channel_id: str = ""  # with the slack-bot-token secret: one thread per incident (Slack Web API)
    github_org: str = "aiops-02"
    incidents_repo: str = "expense-incidents"
    incidents_branch: str = "main"
    github_read_repos: list[str] = Field(
        default_factory=lambda: [
            "expense-infra-eks-v1.5.0",
            "expense-backend-v1",
            "expense-frontend-v1",
            "expense-mysql-v1",
        ]
    )

    # ---- Secrets: files from Secret aiops-agent, mounted read-only at /etc/aiops/secrets
    secrets_dir: str = "/etc/aiops/secrets"

    # ---- Storage
    data_dir: str = "/data"
    cluster_name: str = "expense-eks"

    def secret(self, name: str) -> str:
        p = Path(self.secrets_dir) / name
        try:
            return p.read_text(encoding="utf-8").strip()
        except FileNotFoundError:
            return ""

    @property
    def db_path(self) -> str:
        return str(Path(self.data_dir) / "aiops.sqlite3")


@lru_cache
def get_settings() -> Settings:
    return Settings()
