"""Alertmanager API v2, GET only (never silences or POSTs)."""

from __future__ import annotations

from . import Tool, ToolContext, get_json, nb, ns


async def am_alerts(ctx: ToolContext, filter: str | None, inhibited: bool | None) -> object:
    params: dict[str, object] = {"active": "true", "silenced": "true",
                                 "inhibited": "true" if inhibited is not False else "false"}
    if filter:
        params["filter"] = filter
    data = await get_json(ctx, f"{ctx.settings.alertmanager_url}/api/v2/alerts", params=params)
    out = []
    for a in data if isinstance(data, list) else []:
        out.append({"labels": a.get("labels"), "annotations": a.get("annotations"), "startsAt": a.get("startsAt"),
                    "status": a.get("status"), "fingerprint": a.get("fingerprint")})
    return out[:200]


TOOLS = [
    Tool("am_alerts",
         "Alerts currently in Alertmanager, including inhibited and silenced ones (their status says which). "
         "Use it to see alerts muted by inhibit rules, which are not delivered to the agent.",
         {"filter": ns('Matcher, e.g. namespace="expense" or alertname=~"MySQL.*"; null = all'),
          "inhibited": nb("Include inhibited alerts (default true)")},
         am_alerts),
]
