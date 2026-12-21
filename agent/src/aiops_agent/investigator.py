"""The Bedrock tool-use loop (spec §6). Claude Sonnet 5.5 on Claude in Amazon Bedrock (bedrock-mantle).

Rules this module keeps (Sonnet 5.5):
- History is append-only: every response.content is appended unchanged; nothing earlier is edited,
  reordered or dropped. Tool results are truncated and redacted BEFORE they are appended.
- thinking = adaptive; no budget_tokens, no thinking.disabled, no temperature/top_p/top_k.
- tool_choice is never forced (any/tool return a 400); the final RCA uses structured outputs.
- Refusals: stop_reason "refusal" is checked before content is read. The client-side
  BetaRefusalFallbackMiddleware retries on the fallback model when one is configured.
"""

from __future__ import annotations

import asyncio
import json
import logging
import time
from dataclasses import dataclass, field
from datetime import datetime
from importlib import resources
from typing import Any, Callable

import anthropic
import jsonschema

from .config import Settings
from .metrics import BEDROCK_REFUSALS, BEDROCK_TOKENS, TOOL_CALLS
from .redact import redact
from .store import Store, iso
from .tools import Tool, ToolContext, ToolError, dumps

log = logging.getLogger(__name__)

FINAL_INSTRUCTION = (
    "Write the final answer now from the evidence above. Do not call any more tools. "
    "Answer only with the JSON object of the required schema."
)
LIMIT_NOTE = ("[agent] The investigation limit was reached ({reason}). No more tool calls are possible. "
              "Set confidence to low unless the evidence above is conclusive.")


def load_prompt(name: str) -> str:
    return resources.files("aiops_agent.prompts").joinpath(name).read_text(encoding="utf-8")


def make_client(settings: Settings) -> Any:
    """SigV4 from the AWS credential chain (EKS Pod Identity). Never pass keys; AWS_BEARER_TOKEN_BEDROCK must
    not be set (it would take priority).
    bedrock_api=runtime: AsyncAnthropicBedrock (bedrock-runtime InvokeModel[WithResponseStream]); the model ID
    is a cross-region inference profile such as global.anthropic.claude-sonnet-5-5.
    bedrock_api=mantle: AsyncAnthropicBedrockMantle (bedrock-mantle Messages endpoint, anthropic.* IDs)."""
    middleware = []
    if settings.bedrock_fallback_model_id:
        middleware.append(anthropic.BetaRefusalFallbackMiddleware([{"model": settings.bedrock_fallback_model_id}]))
    cls = anthropic.AsyncAnthropicBedrockMantle if settings.bedrock_api == "mantle" else anthropic.AsyncAnthropicBedrock
    return cls(
        aws_region=settings.aws_region,
        base_url=settings.bedrock_base_url or None,
        max_retries=4,
        timeout=600.0,
        middleware=middleware or None,
    )


@dataclass
class Result:
    output: dict[str, Any] | None = None
    model: str = ""
    error: str | None = None
    tool_calls: int = 0
    limited: str | None = None
    usage: dict[str, int] = field(default_factory=dict)


class Investigator:
    def __init__(self, settings: Settings, client: Any, tools: list[Tool], tool_ctx: ToolContext, store: Store,
                 clock: Callable[[], datetime]) -> None:
        self.s = settings
        self.client = client
        self.tools = {t.name: t for t in tools}
        self.tool_ctx = tool_ctx
        self.store = store
        self.clock = clock
        self.system_text = load_prompt("system.md")
        defs = [t.definition() for t in tools]
        if defs:
            defs[-1] = {**defs[-1], "cache_control": {"type": "ephemeral"}}  # caches tools + system
        self.tool_defs = defs
        self.system = [{"type": "text", "text": self.system_text, "cache_control": {"type": "ephemeral"}}]

    # ---- one request
    def _params(self, messages: list[dict[str, Any]], schema: dict[str, Any] | None) -> dict[str, Any]:
        output_config: dict[str, Any] = {"effort": self.s.effort}
        if schema is not None:
            output_config["format"] = {"type": "json_schema", "schema": schema}
        return {
            "model": self.s.bedrock_model_id,
            "max_tokens": self.s.max_tokens,
            "system": self.system,
            "tools": self.tool_defs,  # same list on every call, so the cached prefix survives
            "messages": messages,
            "thinking": {"type": "adaptive"},
            "output_config": output_config,
        }

    async def _send(self, params: dict[str, Any]) -> Any:
        async with self.client.beta.messages.stream(**params) as stream:
            return await stream.get_final_message()

    def _account(self, resp: Any, res: Result) -> int:
        u = resp.usage
        model = getattr(resp, "model", self.s.bedrock_model_id) or self.s.bedrock_model_id
        vals = {"input": u.input_tokens or 0, "output": u.output_tokens or 0,
                "cache_read": getattr(u, "cache_read_input_tokens", 0) or 0,
                "cache_write": getattr(u, "cache_creation_input_tokens", 0) or 0}
        for k, v in vals.items():
            BEDROCK_TOKENS.labels(model=model, type=k).inc(v)
            res.usage[k] = res.usage.get(k, 0) + v
        res.model = model
        log.info("bedrock call", extra={"model": model, **vals})
        total = sum(vals.values())
        self.store.add_tokens(self.clock(), total)
        return vals["input"] + vals["cache_read"] + vals["cache_write"]

    # ---- tools
    async def _run_tool(self, inc_id: str, block: Any) -> dict[str, Any]:
        tool = self.tools.get(block.name)
        args = dict(block.input or {})
        started = time.monotonic()
        error: str | None = None
        try:
            if tool is None:
                raise ToolError(f"unknown tool {block.name}")
            args = tool.check_input(args)
            out = await asyncio.wait_for(tool.fn(self.tool_ctx, **args), timeout=90)
            text = out if isinstance(out, str) else dumps(out)
            TOOL_CALLS.labels(tool=block.name, result="ok").inc()
        except asyncio.TimeoutError:
            error = "tool timed out after 90 s; narrow the query"
        except ToolError as e:
            error = str(e)
        except Exception as e:  # noqa: BLE001 - a tool bug must not kill the investigation
            log.exception("tool crashed", extra={"tool": block.name})
            error = f"{type(e).__name__} in tool {block.name}"
        if error:
            TOOL_CALLS.labels(tool=block.name, result="error").inc()
            text = error
        text = redact(text, emails=self.s.redact_emails)
        size = len(text)
        if size > self.s.tool_result_max_chars:
            rest = text[self.s.tool_result_max_chars:]
            text = (text[: self.s.tool_result_max_chars]
                    + f"\n[truncated: {rest.count(chr(10)) + 1} more lines / {len(rest)} chars, narrow the query]")
        self.store.add_evidence(inc_id, iso(self.clock()), block.name, args, int((time.monotonic() - started) * 1000),
                                size, error)
        result: dict[str, Any] = {"type": "tool_result", "tool_use_id": block.id, "content": text}
        if error:
            result["is_error"] = True
        return result

    # ---- the loop
    async def run(self, inc_id: str, first_message: str, schema: dict[str, Any]) -> Result:
        state = anthropic.BetaFallbackState() if self.s.bedrock_fallback_model_id else None
        if state is not None:
            with state:
                return await self._run(inc_id, first_message, schema)
        return await self._run(inc_id, first_message, schema)

    async def _run(self, inc_id: str, first_message: str, schema: dict[str, Any]) -> Result:
        res = Result()
        messages: list[dict[str, Any]] = []
        pending: list[dict[str, Any]] = [{"type": "text", "text": first_message}]
        started = time.monotonic()
        input_tokens = 0
        final = False
        final_attempts = 0
        while True:
            reason = self._limit_reason(res, started, input_tokens)
            if reason and not final:
                res.limited = reason
                final = True
                pending.append({"type": "text", "text": LIMIT_NOTE.format(reason=reason)})
            if final:
                pending.append({"type": "text", "text": FINAL_INSTRUCTION})
                final_attempts += 1
            messages.append({"role": "user", "content": pending})
            pending = []
            try:
                resp = await self._send(self._params(messages, schema if final else None))
            except anthropic.RateLimitError:
                res.error = "Bedrock rate limit (after retries)"
                return res
            except anthropic.APIStatusError as e:
                res.error = f"Bedrock HTTP {e.status_code}: {str(e.message)[:200]}"
                return res
            except anthropic.APIConnectionError:
                res.error = "cannot reach Bedrock (after retries)"
                return res
            input_tokens += self._account(resp, res)

            if resp.stop_reason == "refusal":
                details = getattr(resp, "stop_details", None)
                category = (getattr(details, "category", None) if details else None) or "unknown"
                BEDROCK_REFUSALS.labels(category=str(category)).inc()
                res.error = f"model refused (category {category})"
                return res

            messages.append({"role": "assistant", "content": resp.content})  # unchanged: append-only
            tool_uses = [b for b in resp.content if getattr(b, "type", None) == "tool_use"]

            if final:
                if tool_uses:  # it ignored the instruction: answer each, ask once more
                    if final_attempts >= 2:
                        res.error = "model kept calling tools after the final instruction"
                        return res
                    pending = [{"type": "tool_result", "tool_use_id": b.id, "is_error": True,
                                "content": "investigation closed, write the final answer"} for b in tool_uses]
                    continue
                return self._parse(resp, schema, res)

            if resp.stop_reason == "tool_use" and tool_uses:
                res.tool_calls += len(tool_uses)
                pending = list(await asyncio.gather(*(self._run_tool(inc_id, b) for b in tool_uses)))
                continue
            # end_turn / max_tokens / pause: ask for the structured answer
            final = True

    def _limit_reason(self, res: Result, started: float, input_tokens: int) -> str | None:
        if res.tool_calls >= self.s.max_tool_calls:
            return f"{self.s.max_tool_calls} tool calls"
        if time.monotonic() - started >= self.s.max_wall_seconds:
            return f"{self.s.max_wall_seconds} s wall time"
        if input_tokens >= self.s.max_input_tokens_per_investigation:
            return f"{self.s.max_input_tokens_per_investigation} input tokens"
        if self.store.tokens_today(self.clock()) >= self.s.daily_token_budget:
            return "daily token budget"
        return None

    @staticmethod
    def _parse(resp: Any, schema: dict[str, Any], res: Result) -> Result:
        text = "".join(getattr(b, "text", "") for b in resp.content if getattr(b, "type", None) == "text").strip()
        try:
            data = json.loads(text)
            jsonschema.validate(data, schema)
        except (ValueError, jsonschema.ValidationError) as e:
            res.error = f"final answer did not match the schema: {str(e)[:200]}"
            return res
        res.output = data
        return res


async def self_test(client: Any, settings: Settings) -> tuple[bool, str]:
    """One tiny request: proves the Pod Identity credentials and the model access (spec §6.1)."""
    try:
        await client.beta.messages.create(
            model=settings.bedrock_model_id, max_tokens=64,
            messages=[{"role": "user", "content": "Reply with: ok"}],
            output_config={"effort": "low"},
        )
        return True, "ok"
    except (anthropic.AuthenticationError, anthropic.PermissionDeniedError) as e:
        return False, f"access denied: {str(e.message)[:200]}"
    except anthropic.NotFoundError as e:
        return False, f"model not found/enabled: {str(e.message)[:200]}"
    except anthropic.APIStatusError as e:
        # Reached Bedrock and was authenticated; the request itself was rejected (still usable).
        return True, f"reachable (HTTP {e.status_code})"
    except anthropic.APIConnectionError:
        return False, "cannot reach Bedrock"
    except Exception as e:  # noqa: BLE001 - e.g. botocore NoCredentialsError
        return False, f"{type(e).__name__}: {e}"[:200]


def first_message(inc_id: str, now: datetime, alerts: list[dict[str, Any]], *, rca_markdown: str | None = None,
                  timeline: list[tuple[str, str]] | None = None, followup_n: int = 0) -> str:
    parts = [f"Incident {inc_id}. Current time (UTC): {iso(now)}.", ""]
    if rca_markdown is None:
        parts += ["These alerts fired together (Alertmanager, grouped over the last minutes). Investigate and find "
                  "the root cause.", "", "```json", json.dumps(alerts, indent=1, sort_keys=True), "```"]
    else:
        parts += [f"This is follow-up {followup_n} of an incident that already has an RCA (below, as data). "
                  "New alerts fired after the RCA. Decide whether they belong to this incident (a consequence, a "
                  "recurrence, a side effect of remediation) or are a new, unrelated incident, and what changed "
                  "since the RCA. Revise the root cause only if the new evidence changes it.", "",
                  "New alerts:", "```json", json.dumps(alerts, indent=1, sort_keys=True), "```", "",
                  "Incident timeline so far:", *[f"- {t} {e}" for t, e in (timeline or [])], "",
                  "<previous_rca>", rca_markdown, "</previous_rca>"]
    return "\n".join(parts)
