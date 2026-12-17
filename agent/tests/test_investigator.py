from __future__ import annotations

import copy
import json
from types import SimpleNamespace as NS
from typing import Any

import httpx

from aiops_agent.investigator import FINAL_INSTRUCTION, Investigator
from aiops_agent.rca import RCA_SCHEMA
from aiops_agent.tools import Tool, ToolContext, ToolError, s
from conftest import rca


def usage(i=1000, o=200, cr=0, cw=0):
    return NS(input_tokens=i, output_tokens=o, cache_read_input_tokens=cr, cache_creation_input_tokens=cw)


def tool_use(id_, name, inp):
    return NS(type="tool_use", id=id_, name=name, input=inp)


def text(t):
    return NS(type="text", text=t)


def msg(content, stop="end_turn", stop_details=None):
    return NS(content=content, stop_reason=stop, usage=usage(), model="anthropic.claude-sonnet-5-5",
              stop_details=stop_details)


class FakeStream:
    def __init__(self, resp):
        self.resp = resp

    async def __aenter__(self):
        return self

    async def __aexit__(self, *a):
        return False

    async def get_final_message(self):
        return self.resp


class FakeClient:
    def __init__(self, responses):
        self.responses = list(responses)
        self.requests: list[dict[str, Any]] = []
        self.beta = NS(messages=NS(stream=self.stream))

    def stream(self, **params):
        self.requests.append(copy.deepcopy(params))
        return FakeStream(self.responses.pop(0))


def plain(o):
    if isinstance(o, NS):
        return {k: plain(v) for k, v in vars(o).items()}
    if isinstance(o, dict):
        return {k: plain(v) for k, v in o.items()}
    if isinstance(o, list):
        return [plain(v) for v in o]
    return o


async def echo(ctx, q):
    return {"q": q, "password": "hunter2"}


async def boom(ctx, q):
    raise ToolError("backend down")


async def big(ctx, q):
    return "x\n" * 50_000


def make(settings, store, clock, responses, **set_over):
    for k, v in set_over.items():
        setattr(settings, k, v)
    tools = [Tool("echo", "echo", {"q": s("q")}, echo), Tool("boom", "fails", {"q": s("q")}, boom),
             Tool("big", "big", {"q": s("q")}, big)]
    ctx = ToolContext(settings=settings, http=httpx.AsyncClient(), now=clock)
    client = FakeClient(responses)
    return Investigator(settings, client, tools, ctx, store, clock), client


async def test_loop_parallel_tools_append_only_and_final_schema(settings, store, clock):
    responses = [
        msg([NS(type="thinking", thinking="", signature="sig1"), tool_use("t1", "echo", {"q": "a"}),
             tool_use("t2", "boom", {"q": "b"})], stop="tool_use"),
        msg([tool_use("t3", "big", {"q": "c"})], stop="tool_use"),
        msg([text("I have enough.")], stop="end_turn"),
        msg([text(json.dumps(rca()))], stop="end_turn"),
    ]
    inv, client = make(settings, store, clock, responses)
    res = await inv.run("INC-1", "alerts...", RCA_SCHEMA)
    assert res.error is None and res.output["title"] == "MySQL scaled to zero"
    assert res.tool_calls == 3

    reqs = client.requests
    # every request: adaptive thinking, effort, no forced tool_choice, no sampling, no budget_tokens
    for r in reqs:
        assert r["thinking"] == {"type": "adaptive"}
        assert r["output_config"]["effort"] == "medium"
        assert "tool_choice" not in r and "temperature" not in r and "top_p" not in r and "top_k" not in r
        assert "budget_tokens" not in json.dumps(plain(r))
        assert r["tools"] == reqs[0]["tools"] and r["system"] == reqs[0]["system"]
        assert r["tools"][-1]["cache_control"] == {"type": "ephemeral"}
        assert r["system"][0]["cache_control"] == {"type": "ephemeral"}
    # append-only: each request's history starts with the previous request's history, unchanged
    for a, b in zip(reqs, reqs[1:]):
        prev, nxt = plain(a["messages"]), plain(b["messages"])
        assert json.dumps(nxt[: len(prev)]) == json.dumps(prev)
    # both parallel results in ONE user message; errors flagged; secrets redacted; big result truncated
    results = reqs[1]["messages"][2]["content"]
    assert [r["tool_use_id"] for r in results] == ["t1", "t2"]
    assert results[1]["is_error"] is True and "hunter2" not in results[0]["content"]
    big_result = reqs[2]["messages"][4]["content"][0]["content"]
    assert "[truncated:" in big_result and len(big_result) < settings.tool_result_max_chars + 200
    # the final call: structured output, same tools, final instruction appended
    final = reqs[-1]
    assert final["output_config"]["format"]["type"] == "json_schema"
    assert final["messages"][-1]["content"][-1]["text"] == FINAL_INSTRUCTION
    assert "format" not in reqs[0]["output_config"]
    # evidence log
    assert [e["tool"] for e in store.evidence("INC-1")] == ["echo", "boom", "big"]


async def test_refusal_is_handled(settings, store, clock):
    inv, _ = make(settings, store, clock, [msg([], stop="refusal", stop_details=NS(category="cyber"))])
    res = await inv.run("INC-1", "alerts", RCA_SCHEMA)
    assert res.output is None and "refused" in res.error and "cyber" in res.error


async def test_tool_call_limit_forces_final_answer(settings, store, clock):
    responses = [msg([tool_use(f"t{i}", "echo", {"q": "x"})], stop="tool_use") for i in range(3)]
    responses.append(msg([text(json.dumps(rca(confidence="low")))]))
    inv, client = make(settings, store, clock, responses, max_tool_calls=3)
    res = await inv.run("INC-1", "alerts", RCA_SCHEMA)
    assert res.limited == "3 tool calls" and res.output["confidence"] == "low"
    last = client.requests[-1]["messages"][-1]["content"]
    # tool results of the last turn and the limit note go in the same user message (no two user turns in a row)
    assert last[0]["type"] == "tool_result" and "limit was reached" in last[1]["text"]
    roles = [m["role"] for m in client.requests[-1]["messages"]]
    assert all(a != b for a, b in zip(roles, roles[1:]))


async def test_tool_use_in_final_answer_gets_error_results(settings, store, clock):
    responses = [msg([text("done")]), msg([tool_use("t9", "echo", {"q": "x"})], stop="tool_use"),
                 msg([text(json.dumps(rca()))])]
    inv, client = make(settings, store, clock, responses)
    res = await inv.run("INC-1", "alerts", RCA_SCHEMA)
    assert res.output is not None
    third = client.requests[2]["messages"][-1]["content"]
    assert third[0]["is_error"] is True and third[0]["tool_use_id"] == "t9"


async def test_invalid_json_fails_gracefully(settings, store, clock):
    inv, _ = make(settings, store, clock, [msg([text("done")]), msg([text('{"title": 1}')])])
    res = await inv.run("INC-1", "alerts", RCA_SCHEMA)
    assert res.output is None and "schema" in res.error


async def test_tokens_counted_against_daily_budget(settings, store, clock):
    inv, _ = make(settings, store, clock, [msg([text("done")]), msg([text(json.dumps(rca()))])])
    await inv.run("INC-1", "alerts", RCA_SCHEMA)
    assert store.tokens_today(clock()) == 2 * 1200
