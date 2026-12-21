from __future__ import annotations

import json
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

import pytest

from aiops_agent.config import Settings
from aiops_agent.investigator import Result
from aiops_agent.store import Store
from aiops_agent.webhook import AMPayload

FIXTURES = Path(__file__).parent / "fixtures"


class Clock:
    def __init__(self) -> None:
        self.t = datetime(2026, 12, 17, 10, 0, 30, tzinfo=timezone.utc)

    def __call__(self) -> datetime:
        return self.t

    def advance(self, **kw: float) -> None:
        self.t += timedelta(**kw)


class FakeSlack:
    """threaded=False: the webhook (post() returns "webhook"). threaded=True: the Web API (ts per message)."""

    def __init__(self, threaded: bool = False) -> None:
        self.threaded = threaded
        self.posts: list[tuple[str, list[str]]] = []
        self.threads: list[str | None] = []  # thread_ts of each post (None = channel message)
        self.updates: list[tuple[str, str]] = []  # (ts, header)
        self.uploads: list[tuple[str, str, str]] = []  # (filename, thread_ts, content)

    async def post(self, header: str, sections: list[str], *, thread_ts: str | None = None) -> str | None:
        self.posts.append((header, sections))
        self.threads.append(thread_ts if self.threaded else None)
        return f"ts-{len(self.posts)}" if self.threaded else "webhook"

    async def update(self, ts: str, header: str, sections: list[str]) -> bool:
        self.updates.append((ts, header))
        return True

    async def upload(self, filename: str, content: str, *, thread_ts: str, title: str = "") -> bool:
        self.uploads.append((filename, thread_ts, content))
        return True

    def headers(self) -> list[str]:
        return [h for h, _ in self.posts]


class FakeRepo:
    def __init__(self, enabled: bool = True) -> None:
        self.enabled = enabled
        self.commits: list[tuple[str, dict[str, str]]] = []
        self.index: list[dict[str, Any]] = []

    async def commit(self, files: dict[str, str], message: str) -> bool:
        self.commits.append((message, files))
        self.index = json.loads(files["index.json"])
        return True

    async def read_index(self) -> list[dict[str, Any]]:
        return list(self.index)

    def file_url(self, path: str) -> str:
        return f"https://github.com/aiops-02/expense-incidents/blob/main/{path}"


def rca(**over: Any) -> dict[str, Any]:
    base = {
        "title": "MySQL scaled to zero", "severity": "critical", "summary": "mysql-0 is gone.",
        "impact": "All API calls fail.", "timeline": [{"time": "2026-12-17T10:00:00Z", "event": "scaled to 0"}],
        "root_cause": "StatefulSet mysql scaled to 0 replicas.", "root_cause_category": "database",
        "contributing_factors": [], "evidence": [{"claim": "mysql_up is 0", "signal": "metrics",
                                                  "query_or_ref": "mysql_up", "datasource": "prometheus"}],
        "remediation": [{"action": "Scale back", "command": "kubectl -n expense scale sts mysql --replicas=1",
                         "risk": "low", "verify": "kubectl -n expense get pod mysql-0"}],
        "prevention": [], "confidence": "high", "not_checked": [], "related_incidents": [], "services": ["mysql"],
    }
    base.update(over)
    return base


def followup(**over: Any) -> dict[str, Any]:
    base = {"related": True, "related_confidence": 0.9, "related_reason": "same root cause", "summary": "s",
            "what_changed": "nothing", "root_cause_changed": False, "revised_root_cause": "", "evidence": [],
            "remediation": [], "confidence": "medium", "not_checked": []}
    base.update(over)
    return base


class FakeInvestigator:
    def __init__(self) -> None:
        self.calls: list[tuple[str, str, dict[str, Any]]] = []
        self.results: list[Result] = []

    async def run(self, inc_id: str, first_message: str, schema: dict[str, Any]) -> Result:
        self.calls.append((inc_id, first_message, schema))
        if self.results:
            return self.results.pop(0)
        is_followup = "related" in schema["properties"]
        return Result(output=followup() if is_followup else rca(), model="anthropic.claude-sonnet-5-5")


@pytest.fixture
def settings(tmp_path: Path) -> Settings:
    sec = tmp_path / "secrets"
    sec.mkdir()
    (sec / "webhook-token").write_text("t0ken-for-tests")
    return Settings(data_dir=str(tmp_path), secrets_dir=str(sec), group_wait_seconds=120, watch_minutes=60,
                    max_incident_hours=6, grafana_public_url="https://grafana.example.com")


@pytest.fixture
def clock() -> Clock:
    return Clock()


@pytest.fixture
def store(settings: Settings) -> Store:
    return Store(settings.db_path)


def payload(name: str, **alert_over: Any) -> AMPayload:
    data = json.loads((FIXTURES / name).read_text())
    for a in data["alerts"]:
        a.update(alert_over)
    return AMPayload.model_validate(data)


def make_alert(name: str, fp: str, starts: str, status: str = "firing", severity: str = "warning",
               namespace: str = "expense") -> AMPayload:
    return AMPayload.model_validate({
        "status": status, "receiver": "aiops-agent",
        "alerts": [{"status": status, "fingerprint": fp, "startsAt": starts,
                    "endsAt": "2026-12-17T11:00:00Z" if status == "resolved" else "0001-01-01T00:00:00Z",
                    "labels": {"alertname": name, "namespace": namespace, "severity": severity},
                    "annotations": {"summary": name}}]})
