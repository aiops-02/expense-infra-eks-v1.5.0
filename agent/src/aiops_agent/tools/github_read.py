"""GitHub, read only: files, commits, code search in the allowlisted repos (spec §5.4).

The repos are public: without github-read-token the agent reads anonymously (60 requests/hour per
IP, and code search needs a token). With the token: 5 000 requests/hour."""

from __future__ import annotations

import base64
from typing import Any
from urllib.parse import quote

from . import Tool, ToolContext, ToolError, get_json, ns, s

MAX_FILE = 200_000
MAX_DIFF = 50_000


def headers(ctx: ToolContext, *, raw: bool = False) -> dict[str, str]:
    h = {"Accept": "application/vnd.github.raw+json" if raw else "application/vnd.github+json",
         "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "aiops-agent"}
    token = ctx.settings.secret("github-read-token")
    if token:
        h["Authorization"] = f"Bearer {token}"
    return h


def check_repo(ctx: ToolContext, repo: str) -> str:
    allowed = set(ctx.settings.github_read_repos) | {ctx.settings.incidents_repo}
    if repo not in allowed:
        raise ToolError(f"repo {repo!r} not allowed; allowed: {sorted(allowed)}")
    return f"{ctx.settings.github_api_url}/repos/{ctx.settings.github_org}/{repo}"


async def github_get_file(ctx: ToolContext, repo: str, path: str, ref: str | None) -> object:
    base = check_repo(ctx, repo)
    data = await get_json(ctx, f"{base}/contents/{quote(path.lstrip('/'))}", params={"ref": ref},
                          headers=headers(ctx))
    if isinstance(data, list):  # a directory
        return [{"name": x.get("name"), "type": x.get("type"), "path": x.get("path")} for x in data]
    if data.get("size", 0) > MAX_FILE:
        raise ToolError(f"file is {data['size']} bytes (> {MAX_FILE}); read a smaller file")
    text = base64.b64decode(data.get("content", "")).decode("utf-8", errors="replace")
    return {"path": data.get("path"), "sha": data.get("sha"), "html_url": data.get("html_url"), "content": text}


async def github_search_code(ctx: ToolContext, repo: str, query: str) -> object:
    check_repo(ctx, repo)
    if not ctx.settings.secret("github-read-token"):
        raise ToolError("code search needs github-read-token; use github_get_file on known paths instead")
    data = await get_json(ctx, f"{ctx.settings.github_api_url}/search/code",
                          params={"q": f"{query} repo:{ctx.settings.github_org}/{repo}", "per_page": 20},
                          headers=headers(ctx))
    return [{"path": i.get("path"), "html_url": i.get("html_url")} for i in data.get("items", [])]


async def github_list_commits(ctx: ToolContext, repo: str, since: str | None, path: str | None) -> object:
    base = check_repo(ctx, repo)
    data = await get_json(ctx, f"{base}/commits", params={"since": since, "path": path, "per_page": 30},
                          headers=headers(ctx))
    return [{"sha": c.get("sha"), "date": c.get("commit", {}).get("committer", {}).get("date"),
             "author": c.get("commit", {}).get("author", {}).get("name"),
             "message": (c.get("commit", {}).get("message") or "")[:300], "html_url": c.get("html_url")}
            for c in data] if isinstance(data, list) else data


async def github_get_commit(ctx: ToolContext, repo: str, sha: str) -> object:
    base = check_repo(ctx, repo)
    c: dict[str, Any] = await get_json(ctx, f"{base}/commits/{quote(sha)}", headers=headers(ctx))
    files, used = [], 0
    for f in c.get("files", []):
        patch = f.get("patch") or ""
        if used + len(patch) > MAX_DIFF:
            patch = "[diff omitted: commit diff larger than 50 KB]"
        used += len(patch)
        files.append({"filename": f.get("filename"), "status": f.get("status"), "additions": f.get("additions"),
                      "deletions": f.get("deletions"), "patch": patch})
    return {"sha": c.get("sha"), "message": c.get("commit", {}).get("message"),
            "date": c.get("commit", {}).get("committer", {}).get("date"), "html_url": c.get("html_url"),
            "files": files}


TOOLS = [
    Tool("github_get_file", "Read a file (or list a directory) in one of the allowlisted GitHub repos.",
         {"repo": s("Repo name, e.g. expense-backend-v1 or expense-infra-eks-v1.5.0"), "path": s("Path in the repo"),
          "ref": ns("Branch, tag or SHA; null = default branch")},
         github_get_file),
    Tool("github_search_code", "Code search in one allowlisted repo (needs the read token).",
         {"repo": s("Repo name"), "query": s("Search terms")}, github_search_code),
    Tool("github_list_commits", "Recent commits of an allowlisted repo, optionally for one path.",
         {"repo": s("Repo name"), "since": ns("RFC3339; null = no limit"), "path": ns("Only commits touching this")},
         github_list_commits),
    Tool("github_get_commit", "One commit with its diff (at most 50 KB of patches).",
         {"repo": s("Repo name"), "sha": s("Commit SHA")}, github_get_commit),
]
