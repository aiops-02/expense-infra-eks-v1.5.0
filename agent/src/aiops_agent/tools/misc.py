from __future__ import annotations

from . import Tool, ToolContext


async def now(ctx: ToolContext) -> object:
    t = ctx.now()
    return {"utc": t.strftime("%Y-%m-%dT%H:%M:%SZ"), "unix": int(t.timestamp())}


TOOLS = [Tool("now", "The current UTC time. Use it instead of guessing.", {}, now)]
