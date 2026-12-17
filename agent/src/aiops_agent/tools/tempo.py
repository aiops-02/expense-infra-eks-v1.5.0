"""Tempo HTTP API, GET only. Traces are summarised (spans with duration, status, errors)."""

from __future__ import annotations

import re
from typing import Any

from . import Tool, ToolContext, ToolError, get_json, ni, ns, s, window

MAX_TRACES = 20
_TRACE_ID = re.compile(r"^[0-9a-fA-F]{16,32}$")


async def tempo_search(ctx: ToolContext, traceql: str, start: str | None, end: str | None, limit: int | None
                       ) -> object:
    st, e = window(start, end, ctx.now())
    return await get_json(ctx, f"{ctx.settings.tempo_url}/api/search",
                          params={"q": traceql, "start": int(st.timestamp()), "end": int(e.timestamp()),
                                  "limit": min(limit or 10, MAX_TRACES)})


def _attr(attrs: list[dict[str, Any]]) -> dict[str, Any]:
    out = {}
    for a in attrs or []:
        v = a.get("value", {})
        out[a.get("key")] = next(iter(v.values()), None) if isinstance(v, dict) and v else None
    return out


def summarise(trace: dict[str, Any]) -> dict[str, Any]:
    spans = []
    for b in trace.get("trace", trace).get("resourceSpans", trace.get("batches", [])) or []:
        service = _attr(b.get("resource", {}).get("attributes", [])).get("service.name")
        for ss in b.get("scopeSpans", b.get("instrumentationLibrarySpans", [])) or []:
            for sp in ss.get("spans", []):
                start, end = int(sp.get("startTimeUnixNano", 0)), int(sp.get("endTimeUnixNano", 0))
                attrs = _attr(sp.get("attributes", []))
                keep = {k: v for k, v in attrs.items() if k and (
                    k.startswith(("http.", "db.", "error", "exception", "url.", "server.", "net.peer"))
                    or k in ("route", "request_id"))}
                spans.append({"service": service, "name": sp.get("name"), "start_ns": start,
                              "duration_ms": round((end - start) / 1e6, 2), "status": sp.get("status", {}),
                              "span_id": sp.get("spanId"), "parent": sp.get("parentSpanId"), "attrs": keep,
                              "events": [e.get("name") for e in sp.get("events", [])][:5]})
    spans.sort(key=lambda x: x["start_ns"])
    return {"span_count": len(spans), "spans": spans[:150]}


async def tempo_get_trace(ctx: ToolContext, trace_id: str) -> object:
    if not _TRACE_ID.match(trace_id):
        raise ToolError("trace_id must be 16-32 hex characters")
    data = await get_json(ctx, f"{ctx.settings.tempo_url}/api/v2/traces/{trace_id}")
    return summarise(data) if isinstance(data, dict) else data


TOOLS = [
    Tool("tempo_search",
         "TraceQL search in Tempo, at most 20 traces, window at most 6 h. "
         'Example: {resource.service.name="expense-backend" && duration > 500ms}.',
         {"traceql": s("TraceQL query"), "start": ns("Start; null = end - 1h"), "end": ns("End; null = now"),
          "limit": ni("Max traces (<= 20); null = 10")},
         tempo_search),
    Tool("tempo_get_trace", "One trace, summarised: spans with service, duration, status and key attributes.",
         {"trace_id": s("Trace ID (hex)")}, tempo_get_trace),
]
