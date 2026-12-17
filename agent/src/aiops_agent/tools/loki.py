"""Loki HTTP API, GET only, tenantless."""

from __future__ import annotations

from . import Tool, ToolContext, ToolError, get_json, ni, ns, s, window

MAX_LINES = 500


async def loki_query_range(ctx: ToolContext, logql: str, start: str | None, end: str | None, limit: int | None
                           ) -> object:
    st, e = window(start, end, ctx.now())
    lim = min(limit or 100, MAX_LINES)
    if lim < 1:
        raise ToolError("limit must be >= 1")
    data = await get_json(ctx, f"{ctx.settings.loki_url}/loki/api/v1/query_range",
                          params={"query": logql, "start": int(st.timestamp() * 1e9), "end": int(e.timestamp() * 1e9),
                                  "limit": lim, "direction": "backward"})
    if not isinstance(data, dict):
        return data
    res = data.get("data", {})
    if res.get("resultType") == "streams":
        streams = []
        for st_ in res.get("result", []):
            streams.append({"labels": st_.get("stream"), "lines": [v[1] for v in st_.get("values", [])]})
        return {"resultType": "streams", "streams": streams}
    return res


async def loki_labels(ctx: ToolContext, label: str | None) -> object:
    base = ctx.settings.loki_url
    if label:
        return await get_json(ctx, f"{base}/loki/api/v1/label/{label}/values")
    return await get_json(ctx, f"{base}/loki/api/v1/labels")


TOOLS = [
    Tool("loki_query_range",
         "LogQL query over Loki (logs or metric queries). At most 500 lines, window at most 6 h, newest first. "
         "Always select by namespace/app labels and filter, e.g. "
         '{namespace="expense", app="backend"} | json | err_code != "".',
         {"logql": s("LogQL query"), "start": ns("Start (RFC3339/now-30m); null = end - 1h"),
          "end": ns("End; null = now"), "limit": ni("Max lines (<= 500); null = 100")},
         loki_query_range),
    Tool("loki_labels", "Loki label names, or the values of one label.",
         {"label": ns("Label name; null = list label names")}, loki_labels),
]
