from __future__ import annotations

import base64
import json

import httpx
import pytest
import respx

from aiops_agent.rca import RCA_SCHEMA, explore_link
from aiops_agent.sinks.incidents_repo import IncidentsRepo, PathNotAllowed, check_path
from aiops_agent.sinks.slack import SlackSink, build_payload
from aiops_agent.tools import (
    ToolContext,
    ToolError,
    all_tools,
    github_read,
    grafana,
    kubernetes,
    loki,
    prometheus,
)


@pytest.fixture
def ctx(settings, clock):
    return ToolContext(settings=settings, http=httpx.AsyncClient(), now=clock)


def test_tool_definitions():
    tools = all_tools()
    names = [t.name for t in tools]
    assert names == sorted(names)
    # no "strict": Bedrock's grammar budget is kept for the RCA json_schema (seen live, 2026-12-21)
    assert not [t.name for t in tools if "strict" in t.definition()]
    for t in tools:
        d = t.definition()
        sch = d["input_schema"]
        assert sch["additionalProperties"] is False and sorted(sch["required"]) == sorted(sch["properties"])
    # no tool can write: nothing named like a mutation
    assert not [n for n in names if any(w in n for w in ("create", "delete", "patch", "update", "silence", "exec"))]


@respx.mock
async def test_prometheus_window_guard(ctx):
    with pytest.raises(ToolError, match="6 h"):
        await prometheus.prom_query_range(ctx, "up", "now-7h", None, None)
    with pytest.raises(ToolError, match="1000 points"):
        await prometheus.prom_query_range(ctx, "up", "now-6h", None, "15s")
    route = respx.get("http://kps-prometheus.monitoring.svc:9090/api/v1/query_range").mock(
        return_value=httpx.Response(200, json={"status": "success", "data": {"result": []}}))
    await prometheus.prom_query_range(ctx, "up", "now-1h", None, "1m")
    assert route.calls[0].request.method == "GET"


@respx.mock
async def test_loki_limit_capped(ctx):
    route = respx.get("http://loki.monitoring.svc:3100/loki/api/v1/query_range").mock(
        return_value=httpx.Response(200, json={"data": {"resultType": "streams", "result": [
            {"stream": {"app": "backend"}, "values": [["1", "line"]]}]}}))
    out = await loki.loki_query_range(ctx, '{app="backend"}', None, None, 5000)
    assert route.calls[0].request.url.params["limit"] == "500"
    assert out["streams"][0]["lines"] == ["line"]


async def test_grafana_endpoint_allowlist(ctx):
    with pytest.raises(ToolError, match="not allowlisted"):
        await grafana.grafana_get(ctx, "/api/admin/users")
    with pytest.raises(ToolError, match="not allowlisted"):
        await grafana.grafana_get(ctx, "/api/dashboards/uid/../../admin")


async def test_github_repo_allowlist(ctx):
    with pytest.raises(ToolError, match="not allowed"):
        await github_read.github_get_file(ctx, "some-other-repo", "README.md", None)


def test_kubernetes_kind_allowlist():
    with pytest.raises(ToolError, match="not allowed"):
        kubernetes._path("secret", "expense")
    assert kubernetes._path("pods", "expense") == "/api/v1/namespaces/expense/pods"
    assert kubernetes._path("ingresses", "expense") == "/apis/networking.k8s.io/v1/namespaces/expense/ingresses"
    assert kubernetes._path("node", None, "ip-10") == "/api/v1/nodes/ip-10"


def test_incidents_path_prefix():
    check_path("incidents/2026/12/INC-20261217-001-x.md")
    check_path("index.json")
    for bad in ("README.md", ".github/workflows/x.yml", "incidents/../README.md", "/index.md", "incidents/a.sh"):
        with pytest.raises(PathNotAllowed):
            check_path(bad)


@respx.mock
async def test_incidents_commit_is_one_tree_commit():
    api = "https://api.github.com/repos/aiops-02/expense-incidents"
    respx.get(f"{api}/git/ref/heads/main").mock(return_value=httpx.Response(200, json={"object": {"sha": "h1"}}))
    respx.get(f"{api}/git/commits/h1").mock(return_value=httpx.Response(200, json={"tree": {"sha": "t1"}}))
    blobs = respx.post(f"{api}/git/blobs").mock(return_value=httpx.Response(201, json={"sha": "b"}))
    tree = respx.post(f"{api}/git/trees").mock(return_value=httpx.Response(201, json={"sha": "t2"}))
    commit = respx.post(f"{api}/git/commits").mock(return_value=httpx.Response(201, json={"sha": "c2"}))
    ref = respx.patch(f"{api}/git/refs/heads/main").mock(return_value=httpx.Response(200, json={}))
    async with httpx.AsyncClient() as http:
        repo = IncidentsRepo("https://api.github.com", "aiops-02", "expense-incidents", "main", "tok", http)
        ok = await repo.commit({"incidents/2026/12/a.md": "hook https://hooks.slack.com/services/T/B/X",
                                "index.json": "[]", "index.md": "#"}, "INC-1: rca")
    assert ok and blobs.call_count == 3 and tree.call_count == 1 and commit.call_count == 1
    assert json.loads(ref.calls[0].request.content) == {"sha": "c2", "force": False}
    assert b"hooks.slack.com" not in blobs.calls[0].request.content


@respx.mock
async def test_slack_retry_and_payload():
    route = respx.post("https://hooks.slack.com/services/T/B/X").mock(
        side_effect=[httpx.Response(500, text="err"), httpx.Response(200, text="ok")])
    async with httpx.AsyncClient() as http:
        sink = SlackSink("https://hooks.slack.com/services/T/B/X", http, backoff=0)
        assert await sink.post("🔴 [INC-1] OPENED — investigating", ["a@b.com logged in", "x" * 5000])
    body = json.loads(route.calls[1].request.content)
    assert body["text"].startswith("🔴 [INC-1] OPENED")
    assert all(len(b["text"]["text"]) <= 3000 for b in body["blocks"])
    assert "a@b.com" not in json.dumps(body)


def test_payload_block_limit():
    p = build_payload("h", [f"s{i}" for i in range(100)])
    assert len(p["blocks"]) == 40


def test_explore_link_and_schema():
    assert explore_link("https://g", "prometheus", "up").startswith("https://g/explore?")
    assert explore_link("https://g", "none", "x") == ""
    assert RCA_SCHEMA["additionalProperties"] is False


@respx.mock
async def test_incidents_search(ctx):
    idx = [{"id": "INC-20261210-001", "title": "MySQL down", "alerts": ["MySQLDown"], "opened": "2026-12-10",
            "path": "incidents/2026/12/INC-20261210-001-mysql-down.md"}]
    respx.get("https://api.github.com/repos/aiops-02/expense-incidents/contents/index.json").mock(
        return_value=httpx.Response(200, json={"content": base64.b64encode(json.dumps(idx).encode()).decode()}))
    from aiops_agent.tools import incidents
    out = await incidents.incidents_search(ctx, "MySQLDown backend")
    assert out[0]["id"] == "INC-20261210-001"


def test_tool_input_is_validated_strict_or_not():
    tools = {t.name: t for t in all_tools()}
    loose = tools["loki_labels"]
    filled = loose.check_input({})  # missing nullable arguments count as null
    assert set(filled) == set(loose.properties) and all(v is None for v in filled.values())
    with pytest.raises(ToolError, match="invalid arguments"):
        loose.check_input({"bogus": 1})
    with pytest.raises(ToolError, match="invalid arguments"):
        tools["prom_query"].check_input({"query": 5})


@respx.mock
async def test_incidents_read_local_copy_first(ctx, tmp_path):
    ctx.settings.data_dir = str(tmp_path)
    repo = tmp_path / "incidents-repo"
    (repo / "incidents/2026/12").mkdir(parents=True)
    idx = [{"id": "INC-20261221-003", "title": "MySQL scaled to 0", "alerts": ["MySQLDown"], "opened": "2026-12-21",
            "path": "incidents/2026/12/INC-20261221-003-probefailed.md"}]
    (repo / "index.json").write_text(json.dumps(idx))
    (repo / idx[0]["path"]).write_text("# INC-20261221-003 local")
    # the GitHub repo does not exist (yet): 404 must not break the search
    respx.get("https://api.github.com/repos/aiops-02/expense-incidents/contents/index.json").mock(
        return_value=httpx.Response(404, json={"message": "Not Found"}))
    from aiops_agent.tools import incidents
    assert (await incidents.incidents_search(ctx, "MySQLDown"))[0]["id"] == "INC-20261221-003"
    assert (await incidents.incidents_get(ctx, "INC-20261221-003")) == "# INC-20261221-003 local"


@respx.mock
async def test_incidents_reviewed_repo_wins_over_local_copy(ctx, tmp_path):
    ctx.settings.data_dir = str(tmp_path)
    repo = tmp_path / "incidents-repo"
    path = "incidents/2026/12/INC-20261221-003-probefailed.md"
    (repo / "incidents/2026/12").mkdir(parents=True)
    local_idx = [{"id": "INC-20261221-003", "title": "agent title", "path": path},
                 {"id": "INC-20261221-004", "title": "only local", "path": "incidents/2026/12/INC-20261221-004-x.md"}]
    (repo / "index.json").write_text(json.dumps(local_idx))
    (repo / path).write_text("agent version")
    api = "https://api.github.com/repos/aiops-02/expense-incidents/contents"
    remote_idx = [{"id": "INC-20261221-003", "title": "reviewed title", "path": path}]
    respx.get(f"{api}/index.json").mock(return_value=httpx.Response(
        200, json={"content": base64.b64encode(json.dumps(remote_idx).encode()).decode()}))
    respx.get(f"{api}/{path}").mock(return_value=httpx.Response(
        200, json={"content": base64.b64encode(b"reviewed version").decode()}))
    from aiops_agent.tools import incidents
    out = await incidents.incidents_search(ctx, "title")
    assert [(i["id"], i["title"]) for i in out] == [("INC-20261221-003", "reviewed title"),
                                                     ("INC-20261221-004", "only local")]
    assert await incidents.incidents_get(ctx, "INC-20261221-003") == "reviewed version"


@respx.mock
async def test_slack_web_api_thread_update_upload():
    api = "https://slack.com/api"
    posts = respx.post(f"{api}/chat.postMessage").mock(side_effect=[
        httpx.Response(200, json={"ok": True, "ts": "111.1"}), httpx.Response(200, json={"ok": True, "ts": "111.2"})])
    upd = respx.post(f"{api}/chat.update").mock(return_value=httpx.Response(200, json={"ok": True, "ts": "111.1"}))
    geturl = respx.post(f"{api}/files.getUploadURLExternal").mock(return_value=httpx.Response(
        200, json={"ok": True, "upload_url": "https://files.slack.com/upload/v1/abc", "file_id": "F1"}))
    put = respx.post("https://files.slack.com/upload/v1/abc").mock(return_value=httpx.Response(200, text="OK"))
    done = respx.post(f"{api}/files.completeUploadExternal").mock(return_value=httpx.Response(200, json={"ok": True}))
    async with httpx.AsyncClient() as http:
        s = SlackSink("", http, bot_token=lambda: "xoxb-test", channel="C123", backoff=0)
        assert s.threaded
        root = await s.post("🔴 [INC-1] OPENED", ["a"])
        reply = await s.post("🧭 [INC-1] RCA", ["b"], thread_ts=root)
        assert (root, reply) == ("111.1", "111.2")
        assert posts.calls[0].request.headers["authorization"] == "Bearer xoxb-test"
        assert "thread_ts" not in json.loads(posts.calls[0].request.content)
        assert json.loads(posts.calls[1].request.content)["thread_ts"] == "111.1"
        assert await s.update(root, "✅ [INC-1] CLOSED", [])
        assert json.loads(upd.calls[0].request.content)["ts"] == "111.1"
        assert await s.upload("INC-1-x.md", "# INC-1 mail a@b.com", thread_ts=root, title="INC-1")
        assert b"length=" in geturl.calls[0].request.content
        assert put.calls[0].request.content == b"# INC-1 mail [email]"  # redacted before upload
        body = json.loads(done.calls[0].request.content)
        assert body == {"files": [{"id": "F1", "title": "INC-1"}], "channel_id": "C123", "thread_ts": "111.1"}


@respx.mock
async def test_slack_web_api_errors():
    api = "https://slack.com/api"
    scope = respx.post(f"{api}/files.getUploadURLExternal").mock(
        return_value=httpx.Response(200, json={"ok": False, "error": "missing_scope"}))
    rl = respx.post(f"{api}/chat.postMessage").mock(side_effect=[
        httpx.Response(429, headers={"retry-after": "0"}), httpx.Response(200, json={"ok": True, "ts": "9.9"})])
    async with httpx.AsyncClient() as http:
        s = SlackSink("", http, bot_token="xoxb-t", channel="C1", backoff=0)
        assert await s.upload("a.md", "x", thread_ts="1.1") is False
        assert scope.call_count == 1  # missing_scope is not retried
        assert await s.post("h", []) == "9.9" and rl.call_count == 2  # 429 waits and retries
        nothreads = SlackSink("", http)
        assert not nothreads.threaded and await nothreads.update("1.1", "h", []) is False
