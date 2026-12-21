"""Past incidents, read only. Two sources:
- the GitHub incidents repo (index.json + files): what a human reviewed, corrected and committed; it WINS
  for any incident it has;
- the agent's own copy (<data_dir>/incidents-repo, same layout), for incidents not committed yet.
A missing, private or rate-limited repo means local only."""

from __future__ import annotations

import base64
import json
import re
from pathlib import Path

from . import Tool, ToolContext, ToolError, get_json, s
from .github_read import headers

_ID = re.compile(r"^INC-\d{8}-\d{3}$")


def _local(ctx: ToolContext) -> Path:
    return Path(ctx.settings.data_dir) / "incidents-repo"


def _local_index(ctx: ToolContext) -> list[dict]:
    try:
        data = json.loads((_local(ctx) / "index.json").read_text(encoding="utf-8"))
        return data if isinstance(data, list) else []
    except (OSError, ValueError):
        return []


async def _remote_index(ctx: ToolContext) -> list[dict]:
    base = f"{ctx.settings.github_api_url}/repos/{ctx.settings.github_org}/{ctx.settings.incidents_repo}"
    try:
        data = await get_json(ctx, f"{base}/contents/index.json", params={"ref": ctx.settings.incidents_branch},
                              headers=headers(ctx))
        return json.loads(base64.b64decode(data.get("content", "")).decode())
    except ToolError:  # repo not pushed yet, private, or rate-limited: the local copy is enough
        return []
    except (ValueError, AttributeError):
        return []


async def _index(ctx: ToolContext) -> list[dict]:
    remote = await _remote_index(ctx)
    for i in remote:
        i["source"] = "incidents repo (reviewed)"
    seen = {i.get("id") for i in remote}
    local = [{**i, "source": "agent copy (not committed yet)"} for i in _local_index(ctx) if i.get("id") not in seen]
    return remote + local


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
            if inc.get("source", "").startswith("incidents repo"):
                base = f"{ctx.settings.github_api_url}/repos/{ctx.settings.github_org}/{ctx.settings.incidents_repo}"
                try:
                    data = await get_json(ctx, f"{base}/contents/{inc['path']}",
                                          params={"ref": ctx.settings.incidents_branch}, headers=headers(ctx))
                    return base64.b64decode(data.get("content", "")).decode("utf-8", errors="replace")
                except ToolError:
                    pass  # fall back to the agent's copy
            f = (_local(ctx) / inc["path"]).resolve()
            if f.is_relative_to(_local(ctx).resolve()) and f.is_file():
                return f.read_text(encoding="utf-8", errors="replace")
            raise ToolError(f"{id}: file {inc['path']} not readable")
    raise ToolError(f"{id} not found in index.json")


TOOLS = [
    Tool("incidents_search",
         "Search past incidents (the reviewed incidents repo, plus the agent's own not-yet-committed copies) "
         "by words: alert names, services, symptoms. "
         "Use it first: have we seen this before?",
         {"query": s("Words, e.g. 'MySQLDown backend 5xx'")}, incidents_search),
    Tool("incidents_get", "The full Markdown RCA of a past incident.", {"id": s("Incident ID, INC-YYYYMMDD-NNN")},
         incidents_get),
]
