"""Read-only investigation tools (spec §6.3).

Every tool is a GET (or an AWS Describe/Get) against an allowlisted backend. There are no
write tools. Schemas are strict: every property is required, optional ones are nullable."""

from __future__ import annotations

import json
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from typing import Any, Awaitable, Callable

import httpx

from ..config import Settings

MAX_WINDOW = timedelta(hours=6)


class ToolError(Exception):
    """A guard or backend error; returned to the model as an is_error tool_result."""


@dataclass
class ToolContext:
    settings: Settings
    http: httpx.AsyncClient
    now: Callable[[], datetime]


ToolFn = Callable[..., Awaitable[Any]]


@dataclass
class Tool:
    name: str
    description: str
    properties: dict[str, Any]
    fn: ToolFn

    def definition(self) -> dict[str, Any]:
        return {
            "name": self.name,
            "description": self.description,
            "strict": True,
            "input_schema": {
                "type": "object",
                "properties": self.properties,
                "required": list(self.properties),
                "additionalProperties": False,
            },
        }


def s(desc: str) -> dict[str, Any]:
    return {"type": "string", "description": desc}


def ns(desc: str) -> dict[str, Any]:
    return {"type": ["string", "null"], "description": desc}


def i(desc: str) -> dict[str, Any]:
    return {"type": "integer", "description": desc}


def ni(desc: str) -> dict[str, Any]:
    return {"type": ["integer", "null"], "description": desc}


def nb(desc: str) -> dict[str, Any]:
    return {"type": ["boolean", "null"], "description": desc}


def parse_time(value: str | None, now: datetime) -> datetime:
    """RFC3339 ('2026-12-17T10:00:00Z'), unix seconds, or 'now' / 'now-<N>m|h'."""
    if value is None or value == "" or value == "now":
        return now
    v = value.strip()
    if v.startswith("now-"):
        n, unit = v[4:-1], v[-1]
        mult = {"s": 1, "m": 60, "h": 3600}.get(unit)
        if mult is None or not n.isdigit():
            raise ToolError(f"bad relative time {value!r}: use now-<N>m or now-<N>h")
        return now - timedelta(seconds=int(n) * mult)
    try:
        return datetime.fromtimestamp(float(v), tz=timezone.utc)
    except ValueError:
        pass
    try:
        dt = datetime.fromisoformat(v.replace("Z", "+00:00"))
    except ValueError as e:
        raise ToolError(f"bad time {value!r}: use RFC3339 UTC, e.g. 2026-12-17T10:00:00Z") from e
    return dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)


def window(start: str | None, end: str | None, now: datetime, default: timedelta = timedelta(hours=1)
           ) -> tuple[datetime, datetime]:
    e = parse_time(end, now)
    st = parse_time(start, now) if start else e - default
    if st >= e:
        raise ToolError("start must be before end")
    if e - st > MAX_WINDOW:
        raise ToolError("window is longer than 6 h: narrow start/end")
    return st, e


def dumps(obj: Any) -> str:
    return json.dumps(obj, default=str, separators=(",", ":"), ensure_ascii=False)


async def get_json(ctx: ToolContext, url: str, *, params: dict[str, Any] | None = None,
                   headers: dict[str, str] | None = None, timeout: float = 30.0) -> Any:
    try:
        r = await ctx.http.get(url, params={k: v for k, v in (params or {}).items() if v is not None},
                               headers=headers, timeout=timeout)
    except httpx.HTTPError as e:
        raise ToolError(f"{type(e).__name__} calling {url}") from e
    if r.status_code >= 400:
        raise ToolError(f"HTTP {r.status_code} from {url}: {r.text[:500]}")
    try:
        return r.json()
    except ValueError:
        return r.text


def all_tools() -> list[Tool]:
    from . import alertmanager, cloudwatch, github_read, grafana, incidents, kubernetes, loki, misc, prometheus, tempo

    tools: list[Tool] = []
    for mod in (prometheus, alertmanager, loki, tempo, kubernetes, grafana, cloudwatch, github_read, incidents,
                misc):
        tools.extend(mod.TOOLS)
    names = [t.name for t in tools]
    assert len(names) == len(set(names)), "duplicate tool name"
    return sorted(tools, key=lambda t: t.name)  # deterministic order keeps the prompt cache stable
