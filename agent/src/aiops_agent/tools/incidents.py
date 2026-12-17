"""Past incidents from the incidents repo (index.json + files), read only."""

from __future__ import annotations

import base64
import json
import re

from . import Tool, ToolContext, ToolError, get_json, s
from .github_read import headers

_ID = re.compile(r"^INC-\d{8}-\d{3}$")


async def _index(ctx: ToolContext) -> list[dict]:
    base = f"{ctx.settings.github_api_url}/repos/{ctx.settings.github_org}/{ctx.settings.incidents_repo}"
    data = await get_json(ctx, f"{base}/contents/index.json", params={"ref": ctx.settings.incidents_branch},
                          headers=headers(ctx))
    try:
        return json.loads(base64.b64decode(data.get("content", "")).decode())
    except (ValueError, AttributeError):
        return []


async def incidents_search(ctx: ToolContext, query: str) -> object:
    words = [w.lower() for w in re.split(r"\W+", query) if len(w) > 2]
    scored = []
    for inc in await _index(ctx):
        hay = json.dumps(inc).lower()
        score = sum(hay.count(w) for w in words)
        if score:
            scored.append((score, inc))
    scored.sort(key=lambda x: (-x[0], x[1].get("opened", "")))
    return [x[1] for x in scored[:10]]


async def incidents_get(ctx: ToolContext, id: str) -> object:
    if not _ID.match(id):
        raise ToolError("id must look like INC-20261217-001")
    for inc in await _index(ctx):
        if inc.get("id") == id:
            base = f"{ctx.settings.github_api_url}/repos/{ctx.settings.github_org}/{ctx.settings.incidents_repo}"
            data = await get_json(ctx, f"{base}/contents/{inc['path']}",
                                  params={"ref": ctx.settings.incidents_branch}, headers=headers(ctx))
            return base64.b64decode(data.get("content", "")).decode("utf-8", errors="replace")
    raise ToolError(f"{id} not found in index.json")


TOOLS = [
    Tool("incidents_search",
         "Search past incidents (index.json of the incidents repo) by words: alert names, services, symptoms. "
         "Use it first: have we seen this before?",
         {"query": s("Words, e.g. 'MySQLDown backend 5xx'")}, incidents_search),
    Tool("incidents_get", "The full Markdown RCA of a past incident.", {"id": s("Incident ID, INC-YYYYMMDD-NNN")},
         incidents_get),
]
