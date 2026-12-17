"""Grafana API with a Viewer service-account token. Only these GET endpoints (spec §5.3):
/api/search, /api/dashboards/uid/:uid, /api/datasources, /api/annotations."""

from __future__ import annotations

import re
from typing import Any
from urllib.parse import quote

from . import Tool, ToolContext, ToolError, get_json, ns, s

ALLOWED = (re.compile(r"^/api/search$"), re.compile(r"^/api/dashboards/uid/[A-Za-z0-9_\-]{1,64}$"),
           re.compile(r"^/api/datasources$"), re.compile(r"^/api/annotations$"))


async def grafana_get(ctx: ToolContext, path: str, params: dict[str, Any] | None = None) -> Any:
    if not any(p.match(path) for p in ALLOWED):
        raise ToolError(f"Grafana endpoint {path} is not allowlisted")
    token = ctx.settings.secret("grafana-token")
    if not token:
        raise ToolError("no Grafana token configured")
    return await get_json(ctx, f"{ctx.settings.grafana_url}{path}", params=params,
                          headers={"Authorization": f"Bearer {token}"})


async def grafana_search_dashboards(ctx: ToolContext, query: str | None, tag: str | None) -> object:
    res = await grafana_get(ctx, "/api/search", {"type": "dash-db", "query": query or "", "tag": tag, "limit": 50})
    return [{"uid": d.get("uid"), "title": d.get("title"), "folder": d.get("folderTitle"), "tags": d.get("tags"),
             "url": d.get("url")} for d in res] if isinstance(res, list) else res


def _panels(panels: list[dict[str, Any]], out: list[dict[str, Any]]) -> None:
    for p in panels or []:
        if p.get("type") == "row":
            _panels(p.get("panels", []), out)
            out.append({"row": p.get("title")})
            continue
        targets = []
        for t in p.get("targets", []) or []:
            q = t.get("expr") or t.get("query") or t.get("rawSql") or t.get("expression")
            if q:
                targets.append({"ds": (t.get("datasource") or {}).get("uid") if isinstance(t.get("datasource"), dict)
                                else t.get("datasource"), "query": q, "legend": t.get("legendFormat")})
        out.append({"id": p.get("id"), "title": p.get("title"), "type": p.get("type"), "targets": targets})


async def grafana_get_dashboard(ctx: ToolContext, uid: str) -> object:
    res = await grafana_get(ctx, f"/api/dashboards/uid/{quote(uid, safe='')}")
    dash = res.get("dashboard", {}) if isinstance(res, dict) else {}
    panels: list[dict[str, Any]] = []
    _panels(dash.get("panels", []), panels)
    return {"uid": dash.get("uid"), "title": dash.get("title"), "tags": dash.get("tags"),
            "url": f"{ctx.settings.grafana_public_url}/d/{dash.get('uid')}",
            "variables": [v.get("name") for v in dash.get("templating", {}).get("list", [])], "panels": panels}


async def grafana_annotations(ctx: ToolContext, dashboard_uid: str | None) -> object:
    now = ctx.now()
    res = await grafana_get(ctx, "/api/annotations", {"from": int((now.timestamp() - 6 * 3600) * 1000),
                                                      "to": int(now.timestamp() * 1000), "limit": 100,
                                                      "dashboardUID": dashboard_uid})
    return [{"time": a.get("time"), "text": a.get("text"), "tags": a.get("tags")} for a in res] \
        if isinstance(res, list) else res


TOOLS = [
    Tool("grafana_search_dashboards",
         "Search Grafana dashboards by title or tag: find which panels the teams use for a service.",
         {"query": ns("Title substring; null = all"), "tag": ns("Tag; null = any")},
         grafana_search_dashboards),
    Tool("grafana_get_dashboard", "A dashboard's panels with their PromQL/LogQL/TraceQL queries (not the full JSON).",
         {"uid": s("Dashboard UID")}, grafana_get_dashboard),
    Tool("grafana_annotations", "Grafana annotations (deploys, notes) of the last 6 h.",
         {"dashboard_uid": ns("Only this dashboard; null = all")}, grafana_annotations),
]
