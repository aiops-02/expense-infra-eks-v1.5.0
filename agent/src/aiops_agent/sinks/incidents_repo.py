"""Writes to the incidents repo (spec §7.1): one commit per change through the Git Data API
(blobs -> tree -> commit -> update ref), so the incident file and both index files change together.

Only paths under incidents/ and index.md / index.json can be written (enforced here). The token
has Contents read/write on that one repo only."""

from __future__ import annotations

import asyncio
import base64
import json
import logging
from collections.abc import Callable
from typing import Any

import httpx

from ..metrics import GITHUB_ERRORS
from ..redact import redact

log = logging.getLogger(__name__)
ALLOWED_TOP = ("index.md", "index.json")


class PathNotAllowed(ValueError):
    pass


def check_path(path: str) -> None:
    if ".." in path.split("/") or path.startswith("/"):
        raise PathNotAllowed(path)
    if path in ALLOWED_TOP:
        return
    if path.startswith("incidents/") and path.endswith(".md"):
        return
    raise PathNotAllowed(path)


class IncidentsRepo:
    def __init__(self, api: str, org: str, repo: str, branch: str, token: str | Callable[[], str],
                 http: httpx.AsyncClient, *, redact_emails: bool = True) -> None:
        self.base = f"{api}/repos/{org}/{repo}"
        self.html = f"https://github.com/{org}/{repo}"
        self.branch = branch
        self._token_src = token  # a callable is read on every request (rotation without restart)
        self._http = http
        self._redact_emails = redact_emails

    @property
    def enabled(self) -> bool:
        """False when no incidents token is configured: the agent then only writes local files."""
        return bool(self._token)

    @property
    def _token(self) -> str:
        return self._token_src() if callable(self._token_src) else self._token_src

    def _h(self) -> dict[str, str]:
        return {"Authorization": f"Bearer {self._token}", "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "aiops-agent"}

    def file_url(self, path: str) -> str:
        return f"{self.html}/blob/{self.branch}/{path}"

    async def _req(self, method: str, path: str, **kw: Any) -> httpx.Response:
        return await self._http.request(method, f"{self.base}{path}", headers=self._h(), timeout=30.0, **kw)

    async def read_index(self) -> list[dict[str, Any]]:
        r = await self._req("GET", "/contents/index.json", params={"ref": self.branch})
        if r.status_code == 404:
            return []
        r.raise_for_status()
        try:
            return json.loads(base64.b64decode(r.json()["content"]).decode())
        except (ValueError, KeyError):
            return []

    async def commit(self, files: dict[str, str], message: str, attempts: int = 4) -> bool:
        """files: path -> full text. Returns True on success."""
        if not self._token:
            log.warning("no incidents token; commit skipped")
            return False
        for p in files:
            check_path(p)
        files = {p: redact(t, emails=self._redact_emails) for p, t in files.items()}
        for attempt in range(attempts):
            try:
                ok = await self._commit_once(files, message)
                if ok:
                    return True
            except httpx.HTTPError as e:
                log.warning("incidents commit error", extra={"error": type(e).__name__, "attempt": attempt})
            await asyncio.sleep(1.5 * (attempt + 1))
        GITHUB_ERRORS.inc()
        return False

    async def _commit_once(self, files: dict[str, str], message: str) -> bool:
        ref = await self._req("GET", f"/git/ref/heads/{self.branch}")
        if ref.status_code in (404, 409):  # empty repo: the first file goes through the Contents API
            return await self._bootstrap(files, message)
        ref.raise_for_status()
        head = ref.json()["object"]["sha"]
        commit = (await self._req("GET", f"/git/commits/{head}")).json()
        tree_items = []
        for path, text in files.items():
            blob = await self._req("POST", "/git/blobs", json={"content": text, "encoding": "utf-8"})
            blob.raise_for_status()
            tree_items.append({"path": path, "mode": "100644", "type": "blob", "sha": blob.json()["sha"]})
        tree = await self._req("POST", "/git/trees", json={"base_tree": commit["tree"]["sha"], "tree": tree_items})
        tree.raise_for_status()
        new = await self._req("POST", "/git/commits",
                              json={"message": message, "tree": tree.json()["sha"], "parents": [head]})
        new.raise_for_status()
        upd = await self._req("PATCH", f"/git/refs/heads/{self.branch}", json={"sha": new.json()["sha"],
                                                                                "force": False})
        if upd.status_code in (409, 422):  # ref moved (someone else committed): re-read and retry
            log.info("incidents ref moved; retrying")
            return False
        upd.raise_for_status()
        return True

    async def _bootstrap(self, files: dict[str, str], message: str) -> bool:
        for path, text in files.items():
            r = await self._req("PUT", f"/contents/{path}", json={
                "message": message, "branch": self.branch,
                "content": base64.b64encode(text.encode()).decode()})
            if r.status_code not in (200, 201):
                log.warning("incidents bootstrap failed", extra={"status": r.status_code})
                return False
        return True
