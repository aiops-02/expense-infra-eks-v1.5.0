"""Slack incoming webhook (spec §7.3): one POST per message, no threads, no edits.
Every message stands alone and starts with the incident ID and state."""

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


class SlackSink:
    def __init__(self, webhook_url: str | Callable[[], str], http: httpx.AsyncClient, *,
                 redact_emails: bool = True, retries: int = 3, backoff: float = 2.0) -> None:
        # A callable is read on every post: the mounted Secret file can be rotated without a restart.
        self._url_src = webhook_url
        self._http = http
        self._redact_emails = redact_emails
        self._retries = retries
        self._backoff = backoff

    @property
    def _url(self) -> str:
        return self._url_src() if callable(self._url_src) else self._url_src

    async def post(self, header: str, sections: list[str]) -> bool:
        url = self._url
        if not url:
            log.warning("slack webhook not configured; message dropped", extra={"header": header[:80]})
            return False
        payload = build_payload(header, sections, redact_emails=self._redact_emails)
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
