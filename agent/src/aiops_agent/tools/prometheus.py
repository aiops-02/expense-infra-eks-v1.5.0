"""Prometheus HTTP API, GET only."""

from __future__ import annotations

from . import Tool, ToolContext, ToolError, get_json, ns, parse_time, s, window

MAX_POINTS = 1000


async def prom_query(ctx: ToolContext, expr: str, time: str | None) -> object:
    t = parse_time(time, ctx.now())
    return await get_json(ctx, f"{ctx.settings.prometheus_url}/api/v1/query",
                          params={"query": expr, "time": t.timestamp()})


async def prom_query_range(ctx: ToolContext, expr: str, start: str | None, end: str | None, step: str | None
                           ) -> object:
    st, e = window(start, end, ctx.now())
    step_s = _step_seconds(step) if step else max(15, int((e - st).total_seconds() / 300))
    if (e - st).total_seconds() / step_s > MAX_POINTS:
        raise ToolError(f"more than {MAX_POINTS} points per series: raise step")
    return await get_json(ctx, f"{ctx.settings.prometheus_url}/api/v1/query_range",
                          params={"query": expr, "start": st.timestamp(), "end": e.timestamp(), "step": step_s})


def _step_seconds(step: str) -> int:
    step = step.strip()
    units = {"s": 1, "m": 60, "h": 3600}
    if step[-1] in units and step[:-1].isdigit():
        return int(step[:-1]) * units[step[-1]]
    if step.isdigit():
        return int(step)
    raise ToolError("step must look like 30s, 1m or 5m")


async def prom_series_labels(ctx: ToolContext, match: str | None, label: str | None) -> object:
    base = ctx.settings.prometheus_url
    now = ctx.now()
    start = (now.timestamp() - 3600)
    if label:
        params = {"start": start, "end": now.timestamp()}
        if match:
            params["match[]"] = match
        return await get_json(ctx, f"{base}/api/v1/label/{label}/values", params=params)
    if not match:
        raise ToolError("give match (a series selector) or label")
    data = await get_json(ctx, f"{base}/api/v1/series",
                          params={"match[]": match, "start": start, "end": now.timestamp()})
    if isinstance(data, dict) and isinstance(data.get("data"), list):
        data["data"] = data["data"][:200]
    return data


async def prom_rules_and_alerts(ctx: ToolContext, alertname: str | None) -> object:
    base = ctx.settings.prometheus_url
    rules = await get_json(ctx, f"{base}/api/v1/rules", params={"type": "alert"})
    alerts = await get_json(ctx, f"{base}/api/v1/alerts")
    out_rules = []
    for g in (rules.get("data", {}).get("groups", []) if isinstance(rules, dict) else []):
        for r in g.get("rules", []):
            if alertname and r.get("name") != alertname:
                continue
            out_rules.append({"group": g.get("name"), "file": g.get("file"), "name": r.get("name"),
                              "query": r.get("query"), "duration": r.get("duration"), "labels": r.get("labels"),
                              "annotations": r.get("annotations"), "state": r.get("state"),
                              "health": r.get("health"), "lastError": r.get("lastError")})
    active = [a for a in (alerts.get("data", {}).get("alerts", []) if isinstance(alerts, dict) else [])
              if not alertname or a.get("labels", {}).get("alertname") == alertname]
    return {"rules": out_rules[:100], "active_alerts": active[:100]}


TOOLS = [
    Tool("prom_query", "Instant PromQL query against Prometheus (GET /api/v1/query).",
         {"expr": s("PromQL expression"), "time": ns("Evaluation time (RFC3339, unix, now-15m); null = now")},
         prom_query),
    Tool("prom_query_range",
         "PromQL range query (GET /api/v1/query_range). Window at most 6 h and at most 1000 points per series.",
         {"expr": s("PromQL expression"), "start": ns("Start (RFC3339/now-1h); null = end - 1h"),
          "end": ns("End; null = now"), "step": ns("Step like 30s or 1m; null = auto")},
         prom_query_range),
    Tool("prom_series_labels",
         "Find series (match) or the values of one label (label, optionally filtered by match), last hour.",
         {"match": ns("Series selector, e.g. {namespace=\"expense\",__name__=~\"db_.*\"}"),
          "label": ns("Label name whose values to list, e.g. __name__ or pod")},
         prom_series_labels),
    Tool("prom_rules_and_alerts",
         "Alerting rules (expression, for, annotations, health) and the currently active alerts in Prometheus.",
         {"alertname": ns("Only this alert rule; null = all")},
         prom_rules_and_alerts),
]
