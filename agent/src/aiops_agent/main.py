"""FastAPI app: POST /alertmanager, GET /healthz, /readyz, /metrics (spec §3.3, §5.7, §9)."""

from __future__ import annotations

import asyncio
import json
import logging
import os
import sys
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from typing import Any, AsyncIterator

import httpx
from fastapi import FastAPI, Request, Response
from fastapi.responses import JSONResponse
from prometheus_client import make_asgi_app
from pydantic import ValidationError

from . import metrics as m
from .config import Settings, get_settings
from .correlator import Correlator
from .investigator import Investigator, make_client, self_test
from .sinks.incidents_repo import IncidentsRepo
from .sinks.slack import SlackSink
from .store import Store
from .tools import ToolContext, all_tools
from .webhook import MAX_BODY_BYTES, AMPayload, check_bearer

log = logging.getLogger("aiops_agent")
_STD = set(logging.LogRecord("", 0, "", 0, "", (), None).__dict__) | {"message", "asctime"}


class JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        out: dict[str, Any] = {"ts": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
                               "level": record.levelname.lower(), "logger": record.name, "msg": record.getMessage()}
        out.update({k: v for k, v in record.__dict__.items() if k not in _STD})
        if record.exc_info:
            out["exc"] = self.formatException(record.exc_info)
        return json.dumps(out, default=str)


def setup_logging() -> None:
    h = logging.StreamHandler(sys.stdout)
    h.setFormatter(JsonFormatter())
    logging.basicConfig(level=os.environ.get("AIOPS_LOG_LEVEL", "INFO"), handlers=[h], force=True)
    logging.getLogger("httpx").setLevel(logging.WARNING)  # never log URLs with tokens


def utcnow() -> datetime:
    return datetime.now(timezone.utc)


class App:
    def __init__(self, settings: Settings) -> None:
        self.s = settings
        self.store = Store(settings.db_path)
        self.http = httpx.AsyncClient(follow_redirects=False)
        self.client = make_client(settings)
        tools = all_tools()
        ctx = ToolContext(settings=settings, http=self.http, now=utcnow)
        self.investigator = Investigator(settings, self.client, tools, ctx, self.store, utcnow)
        # Bot token + channel ID: one thread per incident; without them: the incoming webhook (no threads).
        self.slack = SlackSink(lambda: settings.secret("slack-webhook-url"), self.http,
                               bot_token=lambda: settings.secret("slack-bot-token"),
                               channel=lambda: settings.slack_channel_id, redact_emails=settings.redact_emails)
        self.repo = IncidentsRepo(settings.github_api_url, settings.github_org, settings.incidents_repo,
                                  settings.incidents_branch, lambda: settings.secret("github-incidents-token"), self.http,
                                  redact_emails=settings.redact_emails)
        self.correlator = Correlator(settings, self.store, self.investigator, self.slack, self.repo, utcnow)
        self.bedrock_ok = False
        self.bedrock_msg = "self-test not run yet"
        self._tasks: list[asyncio.Task[None]] = []

    async def start(self) -> None:
        if os.environ.get("AWS_BEARER_TOKEN_BEDROCK"):
            log.error("AWS_BEARER_TOKEN_BEDROCK is set: it would replace Pod Identity. Refusing to use it.")
        self._tasks.append(asyncio.create_task(self._tick_loop(), name="tick"))
        self._tasks.append(asyncio.create_task(self._self_test_loop(), name="self-test"))

    async def stop(self) -> None:
        for t in self._tasks:
            t.cancel()
        await self.http.aclose()

    async def _tick_loop(self) -> None:
        while True:
            try:
                await self.correlator.tick()
            except Exception:  # noqa: BLE001
                log.exception("tick failed")
            await asyncio.sleep(self.s.tick_seconds)

    async def _self_test_loop(self) -> None:
        while True:
            ok, msg = await self_test(self.client, self.s)
            self.bedrock_ok, self.bedrock_msg = ok, msg
            m.BEDROCK_READY.set(1 if ok else 0)
            log.info("bedrock self-test", extra={"ok": ok, "detail": msg, "model": self.s.bedrock_model_id})
            await asyncio.sleep(3600 if ok else 300)


def create_app(settings: Settings | None = None, state: App | None = None) -> FastAPI:
    settings = settings or get_settings()

    @asynccontextmanager
    async def lifespan(app: FastAPI) -> AsyncIterator[None]:
        if state is None:
            setup_logging()
            app.state.core = App(settings)
            if os.environ.get("AWS_BEARER_TOKEN_BEDROCK"):
                raise RuntimeError("AWS_BEARER_TOKEN_BEDROCK must not be set (spec §5.2)")
            await app.state.core.start()
        else:
            app.state.core = state
        yield
        if state is None:
            await app.state.core.stop()

    app = FastAPI(title="aiops-agent", lifespan=lifespan, docs_url=None, redoc_url=None, openapi_url=None)
    app.mount("/metrics", make_asgi_app())

    @app.post("/alertmanager")
    async def alertmanager(request: Request) -> Response:
        core: App = request.app.state.core
        if not check_bearer(request.headers.get("authorization"), core.s.secret("webhook-token")):
            return JSONResponse({"error": "unauthorized"}, status_code=401)
        if int(request.headers.get("content-length") or 0) > MAX_BODY_BYTES:
            return JSONResponse({"error": "body too large"}, status_code=413)
        body = await request.body()
        if len(body) > MAX_BODY_BYTES:
            return JSONResponse({"error": "body too large"}, status_code=413)
        try:
            payload = AMPayload.model_validate_json(body)
        except ValidationError:
            return JSONResponse({"error": "not an Alertmanager webhook v4 payload"}, status_code=400)
        n = core.correlator.receive(payload)  # SQLite inserts only; the work happens in the tick loop
        return JSONResponse({"accepted": n})

    @app.get("/healthz")
    async def healthz() -> dict[str, str]:
        return {"status": "ok"}

    @app.get("/readyz")
    async def readyz(request: Request) -> Response:
        core: App = request.app.state.core
        try:
            db = core.store.ping()
        except Exception:  # noqa: BLE001
            db = False
        ok = db and core.bedrock_ok
        return JSONResponse({"sqlite": db, "bedrock": core.bedrock_ok, "detail": core.bedrock_msg},
                            status_code=200 if ok else 503)

    return app


def run() -> None:
    import uvicorn

    uvicorn.run(create_app(), host="0.0.0.0", port=8080, log_config=None, access_log=False,
                proxy_headers=False, limit_concurrency=64)


if __name__ == "__main__":
    run()
