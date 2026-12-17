"""Alertmanager webhook v4 payload and the bearer-token check (spec §3.3)."""

from __future__ import annotations

import hmac

from pydantic import BaseModel, Field

MAX_BODY_BYTES = 1024 * 1024


class AMAlert(BaseModel):
    status: str
    labels: dict[str, str] = Field(default_factory=dict)
    annotations: dict[str, str] = Field(default_factory=dict)
    startsAt: str
    endsAt: str | None = None
    generatorURL: str | None = None
    fingerprint: str


class AMPayload(BaseModel):
    version: str = "4"
    groupKey: str | None = None
    truncatedAlerts: int = 0
    status: str
    receiver: str
    groupLabels: dict[str, str] = Field(default_factory=dict)
    commonLabels: dict[str, str] = Field(default_factory=dict)
    commonAnnotations: dict[str, str] = Field(default_factory=dict)
    externalURL: str | None = None
    alerts: list[AMAlert]


def check_bearer(header: str | None, expected: str) -> bool:
    """Constant-time compare. An empty expected token rejects everything."""
    if not expected or not header or not header.startswith("Bearer "):
        return False
    return hmac.compare_digest(header[len("Bearer "):].strip().encode(), expected.encode())


def normalise_ts(ts: str | None) -> str | None:
    """Alertmanager sends RFC3339 with nanoseconds; '0001-01-01T00:00:00Z' means 'not ended'."""
    if not ts or ts.startswith("0001-01-01"):
        return None
    return ts
