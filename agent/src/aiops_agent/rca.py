"""RCA JSON schemas (spec §6.5) and the code that renders Markdown (§7.2) and Slack text (§7.3).
The model never writes the Markdown free-form: it fills the schema, and code renders it."""

from __future__ import annotations

import json
import re
from typing import Any
from urllib.parse import quote

from .store import Alert, Incident

_STR = {"type": "string"}
_STRS = {"type": "array", "items": _STR}


def _obj(props: dict[str, Any]) -> dict[str, Any]:
    return {"type": "object", "properties": props, "required": list(props), "additionalProperties": False}


_EVIDENCE = {"type": "array", "items": _obj({
    "claim": _STR,
    "signal": {"type": "string", "enum": ["metrics", "logs", "traces", "events", "kubernetes", "alerts", "github",
                                          "grafana", "cloudwatch", "incidents"]},
    "query_or_ref": {"type": "string", "description": "The exact PromQL/LogQL/TraceQL, kubectl-equivalent or URL"},
    "datasource": {"type": "string", "enum": ["prometheus", "loki", "tempo", "none"]},
})}
_REMEDIATION = {"type": "array", "items": _obj({"action": _STR, "command": _STR, "risk": _STR, "verify": _STR})}
CATEGORIES = ["deploy", "config", "capacity", "dependency", "database", "network", "node", "platform", "unknown"]

RCA_SCHEMA = _obj({
    "title": {"type": "string", "description": "Short incident title, max 80 characters"},
    "severity": {"type": "string", "enum": ["critical", "warning", "info"]},
    "summary": {"type": "string", "description": "At most 3 sentences"},
    "impact": _STR,
    "timeline": {"type": "array", "items": _obj({"time": _STR, "event": _STR})},
    "root_cause": _STR,
    "root_cause_category": {"type": "string", "enum": CATEGORIES},
    "contributing_factors": _STRS,
    "evidence": _EVIDENCE,
    "remediation": _REMEDIATION,
    "prevention": _STRS,
    "confidence": {"type": "string", "enum": ["high", "medium", "low"]},
    "not_checked": _STRS,
    "related_incidents": _STRS,
    "services": _STRS,
})

FOLLOWUP_SCHEMA = _obj({
    "related": {"type": "boolean", "description": "Are the new alerts part of this incident?"},
    "related_confidence": {"type": "number", "description": "0.0-1.0"},
    "related_reason": _STR,
    "summary": _STR,
    "what_changed": _STR,
    "root_cause_changed": {"type": "boolean"},
    "revised_root_cause": {"type": "string", "description": "Empty unless root_cause_changed"},
    "evidence": _EVIDENCE,
    "remediation": _REMEDIATION,
    "confidence": {"type": "string", "enum": ["high", "medium", "low"]},
    "not_checked": _STRS,
})


def slug(text: str) -> str:
    s = re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")
    return s[:50].rstrip("-") or "incident"


def explore_link(grafana: str, datasource: str, query: str) -> str:
    if datasource not in ("prometheus", "loki", "tempo") or not query:
        return ""
    q: dict[str, Any] = {"refId": "A", "datasource": {"type": datasource, "uid": datasource}}
    if datasource == "prometheus":
        q["expr"] = query
    elif datasource == "loki":
        q["expr"] = query
    else:
        q["query"] = query
        q["queryType"] = "traceql"
    panes = {"a": {"datasource": datasource, "queries": [q], "range": {"from": "now-3h", "to": "now"}}}
    return f"{grafana}/explore?schemaVersion=1&panes={quote(json.dumps(panes, separators=(',', ':')))}"


def _md_escape_cell(s: str) -> str:
    return (s or "").replace("|", "\\|").replace("\n", " ")


def _yaml_list(items: list[str]) -> str:
    return "[" + ", ".join(json.dumps(x) for x in items) + "]"


def render_markdown(inc: Incident, alerts: list[Alert], timeline: list[tuple[str, str]], grafana: str,
                    model: str, closure: str | None = None) -> str:
    rca = inc.rca or {}
    services = rca.get("services") or sorted({a.labels.get("app") or a.labels.get("container") or a.labels.get("job", "")
                                              for a in alerts} - {""})
    namespaces = sorted({a.namespace for a in alerts if a.namespace})
    alertnames = sorted({a.alertname for a in alerts})
    title = inc.title or (alertnames[0] if alertnames else inc.id)
    fm = [
        "---", f"id: {inc.id}", f"title: {json.dumps(title)}", f"status: {inc.status}", f"severity: {inc.severity}",
        f"category: {rca.get('root_cause_category', 'unknown')}", f"opened: {inc.opened_at}",
        f"rca_posted: {inc.rca_posted_at or 'null'}", f"closed: {inc.closed_at or 'null'}",
        f"alerts: {_yaml_list(alertnames)}", f"services: {_yaml_list(services)}",
        f"namespaces: {_yaml_list(namespaces)}", f"confidence: {rca.get('confidence', 'null')}",
        f"model: {model}", "---", "",
    ]
    out = fm + [f"# {inc.id} — {title}", ""]
    if not rca:
        out += ["## Summary", "", "_Investigation in progress or failed; see the timeline and evidence below._", ""]
    else:
        out += ["## Summary", "", rca["summary"], "", "## Impact", "", rca["impact"], ""]
    out += ["## Timeline (UTC)", "", "| Time | Event |", "| --- | --- |"]
    events = sorted(set(timeline + [(t["time"], t["event"]) for t in (rca.get("timeline") or [])]))
    out += [f"| {_md_escape_cell(t)} | {_md_escape_cell(e)} |" for t, e in events]
    out += ["", "## Alerts", "", "| Alert | Severity | Namespace | Started | Resolved |", "| --- | --- | --- | --- | --- |"]
    out += [f"| {a.alertname} | {a.severity} | {a.namespace} | {a.starts_at} | {a.ends_at or '—'} |" for a in alerts]
    if rca:
        out += ["", "## Root cause", "", f"**Category:** {rca['root_cause_category']}", "", rca["root_cause"], ""]
        out += ["## Contributing factors", ""] + [f"- {x}" for x in rca["contributing_factors"] or ["None found."]]
        out += ["", "## Evidence", ""] + _evidence_md(rca["evidence"], grafana)
        out += ["", "## Suggested remediation (not executed)", "", "| # | Action | Command | Risk | Verify |",
                "| --- | --- | --- | --- | --- |"]
        out += [f"| {n} | {_md_escape_cell(r['action'])} | `{_md_escape_cell(r['command'])}` | "
                f"{_md_escape_cell(r['risk'])} | {_md_escape_cell(r['verify'])} |"
                for n, r in enumerate(rca["remediation"], 1)]
        out += ["", "## Prevention / follow-ups", ""] + [f"- {x}" for x in rca["prevention"] or ["None."]]
        out += ["", "## Confidence and what was not checked", "", f"**Confidence:** {rca['confidence']}", ""]
        out += [f"- {x}" for x in rca["not_checked"] or ["Nothing noted."]]
        out += ["", "## Related incidents", ""] + [f"- {x}" for x in rca["related_incidents"] or ["None found."]]
    for n, fu in enumerate(inc.followup_list, 1):
        out += ["", f"## Follow-up {n} — {fu.get('at', '')}", "",
                f"**New alerts:** {', '.join(fu.get('alerts', []))}", "",
                f"**Related to this incident:** {'yes' if fu.get('related') else 'no'} "
                f"(confidence {fu.get('related_confidence', 0):.2f}) — {fu.get('related_reason', '')}", "",
                fu.get("summary", ""), "", f"**What changed:** {fu.get('what_changed', '')}", ""]
        if fu.get("root_cause_changed"):
            out += ["### Revised root cause", "", fu.get("revised_root_cause", ""), "",
                    "_The original root cause above is kept as written; this revision supersedes it._", ""]
        if fu.get("evidence"):
            out += ["### Evidence", ""] + _evidence_md(fu["evidence"], grafana) + [""]
        if fu.get("remediation"):
            out += ["### Suggested remediation (not executed)", ""]
            out += [f"{i}. {r['action']}: `{r['command']}` (risk: {r['risk']}; verify: {r['verify']})"
                    for i, r in enumerate(fu["remediation"], 1)]
    if closure:
        out += ["", "## Closure", "", closure]
    return "\n".join(out).rstrip() + "\n"


def _evidence_md(evidence: list[dict[str, Any]], grafana: str) -> list[str]:
    lines = []
    for n, e in enumerate(evidence, 1):
        link = explore_link(grafana, e.get("datasource", "none"), e.get("query_or_ref", ""))
        ref = e.get("query_or_ref", "")
        lines.append(f"{n}. **{e['claim']}** — {e['signal']}" + (f" ([Grafana Explore]({link}))" if link else ""))
        if ref:
            lines += ["", "   ```", *[f"   {x}" for x in ref.splitlines()], "   ```"]
    return lines or ["_No evidence recorded._"]


def index_entry(inc: Incident, alerts: list[Alert]) -> dict[str, Any]:
    rca = inc.rca or {}
    return {"id": inc.id, "title": inc.title, "status": inc.status, "severity": inc.severity,
            "category": rca.get("root_cause_category", "unknown"), "opened": inc.opened_at, "closed": inc.closed_at,
            "alerts": sorted({a.alertname for a in alerts}), "services": rca.get("services", []),
            "summary": rca.get("summary", ""), "root_cause": rca.get("root_cause", "")[:500], "path": inc.path}


def render_index_md(entries: list[dict[str, Any]], repo_url: str) -> str:
    lines = ["# Incidents", "", "Written by the AIOps agent (expense-infra-eks v1.5.0). Newest first.", "",
             "| ID | Opened (UTC) | Severity | Status | Category | Title |", "| --- | --- | --- | --- | --- | --- |"]
    for e in sorted(entries, key=lambda x: x.get("opened", ""), reverse=True):
        lines.append(f"| [{e['id']}]({e['path']}) | {e['opened']} | {e['severity']} | {e['status']} | "
                     f"{e['category']} | {_md_escape_cell(e['title'])} |")
    return "\n".join(lines) + "\n"
