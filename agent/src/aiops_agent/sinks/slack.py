"""Slack (spec §7.3, threads added in agent 1.1.0).

Two modes:
- **Bot token + channel ID** (Slack Web API): one thread per incident. The root message is posted as soon as the
  incident exists and is edited as the state changes; everything else is a reply in that thread, and the final
  incident Markdown is uploaded to the thread at CLOSED. Scopes: chat:write, files:write.
- **Incoming webhook only**: one channel message per post, no threads, no edits, no files (a webhook returns no
  message ID, so it cannot reply in a thread).
"""

from __future__ import annotations

import asyncio
import logging
from collections.abc import Callable
from typing import Any

import httpx

from ..metrics import SLACK_ERRORS
from ..redact import redact

log = logging.getLogger(__name__)
MAX_SECTION = 3000
MAX_BLOCKS = 40
WEBHOOK = "webhook"  # post() result for a successful webhook post (there is no message ts)

Source = str | Callable[[], str]


def _section(text: str) -> dict[str, Any]:
    if len(text) > MAX_SECTION:
        text = text[: MAX_SECTION - 20] + "\n…[truncated]"
    return {"type": "section", "text": {"type": "mrkdwn", "text": text}}


def build_payload(header: str, sections: list[str], *, redact_emails: bool = True) -> dict[str, Any]:
    header = redact(header, emails=redact_emails)
    blocks = [_section(f"*{header}*")]
    for s in sections:
        if s:
            blocks.append(_section(redact(s, emails=redact_emails)))
    blocks = blocks[:MAX_BLOCKS]
    return {"text": header, "blocks": blocks}


def _read(src: Source) -> str:
    return src() if callable(src) else src


class SlackSink:
    def __init__(self, webhook_url: Source, http: httpx.AsyncClient, *, bot_token: Source = "", channel: Source = "",
                 api_url: str = "https://slack.com/api", redact_emails: bool = True, retries: int = 3,
                 backoff: float = 2.0) -> None:
        # Callables are read on every use: the mounted Secret files can be rotated without a restart.
        self._url_src = webhook_url
        self._token_src = bot_token
        self._channel_src = channel
        self._api = api_url.rstrip("/")
        self._http = http
        self._redact_emails = redact_emails
        self._retries = retries
        self._backoff = backoff

    @property
    def threaded(self) -> bool:
        """True when the bot token and channel are set: threads, edits and file uploads are available."""
        return bool(_read(self._token_src) and _read(self._channel_src))

    # ------------------------------------------------------------------ public
    async def post(self, header: str, sections: list[str], *, thread_ts: str | None = None) -> str | None:
        """Posts a message (a thread reply when thread_ts is given and threads are available).
        Returns the message ts (Web API), WEBHOOK (webhook), or None on failure."""
        payload = build_payload(header, sections, redact_emails=self._redact_emails)
        if self.threaded:
            body = {**payload, "channel": _read(self._channel_src), "unfurl_links": False, "unfurl_media": False}
            if thread_ts and thread_ts != WEBHOOK:
                body["thread_ts"] = thread_ts
            data = await self._api_call("chat.postMessage", json=body)
            return str(data["ts"]) if data else None
        return WEBHOOK if await self._webhook(payload) else None

    async def update(self, ts: str, header: str, sections: list[str]) -> bool:
        """Edits a message the bot posted (the incident's root message). No-op without threads."""
        if not self.threaded or not ts or ts == WEBHOOK:
            return False
        payload = build_payload(header, sections, redact_emails=self._redact_emails)
        return await self._api_call("chat.update", json={**payload, "channel": _read(self._channel_src),
                                                         "ts": ts}) is not None

    async def upload(self, filename: str, content: str, *, thread_ts: str, title: str = "") -> bool:
        """Uploads a text file into the thread (files.getUploadURLExternal -> upload -> completeUploadExternal).
        Needs the files:write scope; without it Slack answers missing_scope and the file is skipped."""
        if not self.threaded or not thread_ts or thread_ts == WEBHOOK:
            return False
        raw = redact(content, emails=self._redact_emails).encode("utf-8")
        got = await self._api_call("files.getUploadURLExternal", data={"filename": filename, "length": str(len(raw))})
        if not got:
            return False
        try:
            r = await self._http.post(got["upload_url"], content=raw, timeout=30.0)
            if r.status_code != 200:
                log.warning("slack file upload failed", extra={"status": r.status_code})
                SLACK_ERRORS.inc()
                return False
        except httpx.HTTPError as e:
            log.warning("slack file upload error", extra={"error": type(e).__name__})
            SLACK_ERRORS.inc()
            return False
        done = await self._api_call("files.completeUploadExternal", json={
            "files": [{"id": got["file_id"], "title": title or filename}],
            "channel_id": _read(self._channel_src), "thread_ts": thread_ts})
        return done is not None

    # ------------------------------------------------------------------ transport
    async def _api_call(self, method: str, *, json: dict[str, Any] | None = None,
                        data: dict[str, str] | None = None) -> dict[str, Any] | None:
        headers = {"Authorization": f"Bearer {_read(self._token_src)}"}
        for attempt in range(self._retries + 1):
            try:
                r = await self._http.post(f"{self._api}/{method}", json=json, data=data, headers=headers, timeout=15.0)
                if r.status_code == 429:  # rate limited: Slack says how long to wait
                    await asyncio.sleep(min(float(r.headers.get("retry-after", "1")), 30.0))
                    continue
                body = r.json() if r.headers.get("content-type", "").startswith("application/json") else {}
                if r.status_code == 200 and body.get("ok"):
                    return body
                err = body.get("error", f"HTTP {r.status_code}")
                log.warning("slack api call failed", extra={"method": method, "error": err})
                if err in ("not_in_channel", "channel_not_found", "invalid_auth", "missing_scope", "not_authed",
                           "account_inactive", "token_revoked", "cant_update_message", "message_not_found"):
                    break  # retrying cannot help
            except (httpx.HTTPError, ValueError) as e:
                log.warning("slack api error", extra={"method": method, "error": type(e).__name__})
            if attempt < self._retries:
                await asyncio.sleep(self._backoff * (2 ** attempt))
        SLACK_ERRORS.inc()
        return None

    async def _webhook(self, payload: dict[str, Any]) -> bool:
        url = _read(self._url_src)
        if not url:
            log.warning("slack webhook not configured; message dropped", extra={"header": payload["text"][:80]})
            return False
        for attempt in range(self._retries + 1):
            try:
                r = await self._http.post(url, json=payload, timeout=15.0)
                if r.status_code == 200 and r.text.strip() == "ok":
                    return True
                log.warning("slack post failed", extra={"status": r.status_code, "body": r.text[:100]})
            except httpx.HTTPError as e:
                log.warning("slack post error", extra={"error": type(e).__name__})
            if attempt < self._retries:
                await asyncio.sleep(self._backoff * (2 ** attempt))
        SLACK_ERRORS.inc()
        return False
