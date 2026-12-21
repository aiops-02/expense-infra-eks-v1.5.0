from __future__ import annotations

from aiops_agent.correlator import Correlator
from aiops_agent.investigator import Result
from conftest import FakeInvestigator, FakeRepo, FakeSlack, followup, make_alert, payload


def mk(settings, store, clock, inv=None):
    inv = inv or FakeInvestigator()
    slack, repo = FakeSlack(), FakeRepo()
    return Correlator(settings, store, inv, slack, repo, clock, inline=True), inv, slack, repo


async def test_two_minute_window_one_opened_message(settings, store, clock):
    c, inv, slack, repo = mk(settings, store, clock)
    c.receive(payload("mysql-down.json"))
    await c.tick()  # announced at once, before the 2-minute window ends
    assert slack.headers() == ["🔴 [INC-20261217-001] OPENED — investigating"] and inv.calls == []
    clock.advance(seconds=30)
    c.receive(payload("backend-cannot-reach.json"))
    clock.advance(seconds=60)
    await c.tick()
    assert len(slack.posts) == 1 and inv.calls == []  # still collecting (window starts at the first alert)
    clock.advance(seconds=31)
    await c.tick()
    heads = slack.headers()
    assert heads[0].startswith("🔴 [INC-20261217-001] OPENED")
    assert heads[1].startswith("🧭 [INC-20261217-001] RCA — MySQL scaled to zero")
    assert len(inv.calls) == 1
    assert "MySQLDown" in inv.calls[0][1] and "BackendCannotReachMySQL" in inv.calls[0][1]
    inc = store.get_incident("INC-20261217-001")
    assert inc.state == "MONITORING" and inc.status == "monitoring"
    assert [m for m, _ in repo.commits] == ["INC-20261217-001: opened", "INC-20261217-001: rca"]
    assert inc.path.startswith("incidents/2026/12/INC-20261217-001-")


async def test_resends_are_deduplicated(settings, store, clock):
    c, inv, slack, _ = mk(settings, store, clock)
    for _ in range(3):
        c.receive(payload("mysql-down.json"))
    assert len(store.alerts_for("INC-20261217-001")) == 1


async def test_resolved_only_never_investigates(settings, store, clock):
    c, inv, slack, _ = mk(settings, store, clock)
    c.receive(make_alert("PodNotReady", "f1", "2026-12-17T09:00:00Z", status="resolved"))
    clock.advance(minutes=5)
    await c.tick()
    assert store.active_incidents() == [] and inv.calls == [] and slack.posts == []


async def test_aiops_alerts_are_ignored(settings, store, clock):
    c, inv, slack, _ = mk(settings, store, clock)
    c.receive(make_alert("AIOpsWebhookFailing", "f9", "2026-12-17T10:00:00Z"))
    clock.advance(minutes=5)
    await c.tick()
    assert store.active_incidents() == [] and inv.calls == []


async def _open(c, clock):
    c.receive(payload("mysql-down.json"))
    clock.advance(seconds=121)
    await c.tick()


async def test_follow_up_after_rca_resets_watch(settings, store, clock):
    c, inv, slack, repo = mk(settings, store, clock)
    await _open(c, clock)
    clock.advance(minutes=30)
    c.receive(make_alert("FrontendServing5xx", "f3", "2026-12-17T10:32:00Z", severity="critical"))
    inc = store.get_incident("INC-20261217-001")
    assert inc.state == "FOLLOW_UP_COLLECTING"
    clock.advance(seconds=121)
    await c.tick()
    inc = store.get_incident("INC-20261217-001")
    assert inc.state == "MONITORING" and inc.followups == 1
    assert slack.headers()[-1] == "🔁 [INC-20261217-001] FOLLOW-UP 1"
    assert "previous_rca" in inv.calls[-1][1] and "related" in inv.calls[-1][2]["properties"]
    # watch reset to now + 60 min
    assert inc.watch_until == "2026-12-17T11:34:32Z"
    assert "## Follow-up 1" in repo.commits[-1][1][inc.path]


async def test_close_after_watch_window(settings, store, clock):
    c, inv, slack, repo = mk(settings, store, clock)
    await _open(c, clock)
    c.receive(payload("mysql-down.json", status="resolved", endsAt="2026-12-17T10:05:00Z"))
    clock.advance(minutes=59)
    await c.tick()
    assert store.get_incident("INC-20261217-001").state == "MONITORING"
    clock.advance(minutes=2)
    await c.tick()
    inc = store.get_incident("INC-20261217-001")
    assert inc.state == "CLOSED" and inc.status == "closed"
    assert slack.headers()[-1] == "✅ [INC-20261217-001] CLOSED"
    assert "## Closure" in repo.commits[-1][1][inc.path]


async def test_closed_still_firing(settings, store, clock):
    c, inv, slack, _ = mk(settings, store, clock)
    await _open(c, clock)
    clock.advance(minutes=61)
    await c.tick()
    inc = store.get_incident("INC-20261217-001")
    assert inc.status == "closed-still-firing"
    assert slack.headers()[-1].startswith("⚠️ [INC-20261217-001] CLOSED — still firing: MySQLDown")


async def test_watch_capped_at_six_hours(settings, store, clock):
    c, inv, slack, _ = mk(settings, store, clock)
    await _open(c, clock)
    for n in range(7):  # a new alert every 55 min keeps resetting the watch ...
        clock.advance(minutes=55)
        c.receive(make_alert(f"Alert{n}", f"fp{n}", f"2026-12-17T1{n}:00:00Z"))
        clock.advance(seconds=121)
        await c.tick()
    inc = store.get_incident("INC-20261217-001")
    # ... but never past opened + 6 h
    assert inc.watch_until <= "2026-12-17T16:00:30Z"


async def test_split_unrelated_alert_into_new_incident(settings, store, clock):
    inv = FakeInvestigator()
    c, _, slack, _ = mk(settings, store, clock, inv)
    await _open(c, clock)
    inv.results.append(Result(output=followup(related=False, related_confidence=0.85,
                                              related_reason="different namespace and cause"), model="m"))
    clock.advance(minutes=10)
    c.receive(make_alert("PVCAlmostFull", "f7", "2026-12-17T10:12:00Z", namespace="monitoring"))
    clock.advance(seconds=121)
    await c.tick()
    assert "split into INC-20261217-002" in slack.headers()[-1]
    new = store.get_incident("INC-20261217-002")
    assert new.state == "COLLECTING" and new.parent_id == "INC-20261217-001"
    assert [a.alertname for a in store.alerts_for("INC-20261217-002")] == ["PVCAlmostFull"]
    clock.advance(seconds=121)
    await c.tick()
    assert any(h.startswith("🔴 [INC-20261217-002] OPENED") for h in slack.headers())


async def test_low_confidence_unrelated_stays(settings, store, clock):
    inv = FakeInvestigator()
    c, _, slack, _ = mk(settings, store, clock, inv)
    await _open(c, clock)
    inv.results.append(Result(output=followup(related=False, related_confidence=0.5), model="m"))
    c.receive(make_alert("X", "fx", "2026-12-17T10:05:00Z"))
    clock.advance(seconds=121)
    await c.tick()
    assert store.get_incident("INC-20261217-002") is None


async def test_alerts_during_investigation_are_queued(settings, store, clock):
    inv = FakeInvestigator()
    c, _, slack, _ = mk(settings, store, clock, inv)
    c.receive(payload("mysql-down.json"))
    clock.advance(seconds=121)

    orig = inv.run

    async def run_and_receive(inc_id, msg, schema):
        if len(inv.calls) == 0:  # an alert arrives while the first investigation runs
            c.receive(make_alert("BackendDown", "fq", "2026-12-17T10:02:00Z", severity="critical"))
        return await orig(inc_id, msg, schema)

    inv.run = run_and_receive
    await c.tick()
    inc = store.get_incident("INC-20261217-001")
    assert inc.state == "FOLLOW_UP_COLLECTING" and inc.collect_until == "2026-12-17T10:02:31Z"  # immediate
    await c.tick()
    assert store.get_incident("INC-20261217-001").followups == 1


async def test_failed_investigation(settings, store, clock):
    inv = FakeInvestigator()
    inv.results.append(Result(error="model refused (category cyber)"))
    c, _, slack, repo = mk(settings, store, clock, inv)
    await _open(c, clock)
    inc = store.get_incident("INC-20261217-001")
    assert inc.status == "investigation-failed" and inc.state == "MONITORING"
    assert slack.headers()[-1].startswith("⚠️ [INC-20261217-001] INVESTIGATION FAILED — model refused")
    assert repo.commits[-1][0] == "INC-20261217-001: investigation-failed"
    # a later alert retries the full investigation
    c.receive(make_alert("BackendDown", "fz", "2026-12-17T10:10:00Z"))
    clock.advance(seconds=121)
    await c.tick()
    inc = store.get_incident("INC-20261217-001")
    assert inc.status == "monitoring" and inc.rca_json
    assert sum(h.startswith("🔴") for h in slack.headers()) == 1  # no second OPENED


async def test_daily_budget_skips_investigation(settings, store, clock):
    c, inv, slack, _ = mk(settings, store, clock)
    store.add_tokens(clock(), settings.daily_token_budget)
    await _open(c, clock)
    assert inv.calls == []
    assert any("daily token budget" in h for h in slack.headers())


async def test_restart_recovery_no_duplicate_opened(settings, store, clock):
    c, inv, slack, _ = mk(settings, store, clock)
    c.receive(payload("mysql-down.json"))
    # crash during COLLECTING: a new process with the same SQLite file
    c2, inv2, slack2, _ = mk(settings, store, clock)
    clock.advance(seconds=121)
    await c2.tick()
    assert sum(h.startswith("🔴") for h in slack2.headers()) == 1
    # crash during INVESTIGATING (state saved, OPENED already sent): restart re-runs, no second OPENED
    c.receive(make_alert("Other", "fo", "2026-12-17T10:30:00Z"))  # joins as follow-up
    store.update_incident("INC-20261217-001", state="INVESTIGATING")
    c3, inv3, slack3, _ = mk(settings, store, clock)
    await c3.tick()
    assert not any(h.startswith("🔴") for h in slack3.headers())
    assert len(inv3.calls) == 1


async def test_without_incidents_token_files_are_local_only(settings, store, clock):
    inv = FakeInvestigator()
    slack, repo = FakeSlack(), FakeRepo(enabled=False)
    c = Correlator(settings, store, inv, slack, repo, clock, inline=True)
    await _open(c, clock)
    assert repo.commits == []
    inc = store.get_incident("INC-20261217-001")
    local = c.local_repo
    assert (local / inc.path).read_text(encoding="utf-8").startswith("---\nid: INC-20261217-001")
    assert "INC-20261217-001" in (local / "index.md").read_text(encoding="utf-8")
    rca_msg = slack.posts[-1][1]
    assert any("scripts/get-incidents.sh" in s for s in rca_msg)
    assert not any("github.com" in s for s in rca_msg)


# ---------------------------------------------------------------- Slack threads (agent 1.1.0)
def mkt(settings, store, clock, inv=None):
    inv = inv or FakeInvestigator()
    slack, repo = FakeSlack(threaded=True), FakeRepo(enabled=False)
    return Correlator(settings, store, inv, slack, repo, clock, inline=True), inv, slack, repo


async def test_thread_one_root_everything_else_in_it(settings, store, clock):
    c, inv, slack, _ = mkt(settings, store, clock)
    c.receive(payload("mysql-down.json"))
    await c.tick()
    assert slack.headers() == ["🔴 [INC-20261217-001] OPENED — investigating"] and slack.threads == [None]
    root = "ts-1"
    assert store.get_incident("INC-20261217-001").slack_ts == root

    clock.advance(seconds=30)
    c.receive(payload("backend-cannot-reach.json"))  # joins the window: posted as an alert update
    await c.tick()
    assert slack.headers()[-1] == "📣 [INC-20261217-001] Alert update"
    assert "🟥 firing: BackendCannotReachMySQL" in slack.posts[-1][1][0]

    clock.advance(seconds=91)
    await c.tick()  # window over: investigating + RCA, both in the thread; root edited to RCA
    heads = slack.headers()
    assert heads[2].startswith("🔎 [INC-20261217-001] Investigating") and heads[3].startswith("🧭")
    assert slack.threads[1:] == [root] * (len(slack.posts) - 1)
    assert slack.updates[-1][0] == root and slack.updates[-1][1].startswith("🧭 [INC-20261217-001] RCA — ")

    # resolve everything, wait out the watch window: CLOSED in the thread, root edited, file uploaded
    c.receive(payload("mysql-down.json", status="resolved"))
    c.receive(payload("backend-cannot-reach.json", status="resolved"))
    clock.advance(minutes=61)
    await c.tick()
    assert slack.threads[1:] == [root] * (len(slack.posts) - 1)  # still only one root message
    assert any(h.startswith("✅ [INC-20261217-001] CLOSED") for h in slack.headers())
    assert slack.updates[-1][1].startswith("✅ [INC-20261217-001] CLOSED")
    name, thread, content = slack.uploads[-1]
    assert thread == root and name.startswith("INC-20261217-001-") and name.endswith(".md")
    assert "INC-20261217-001" in content


async def test_split_gets_its_own_thread(settings, store, clock):
    c, inv, slack, _ = mkt(settings, store, clock)
    await _open(c, clock)
    inv.results.append(Result(output=followup(related=False, related_confidence=0.9), model="m"))
    root1 = store.get_incident("INC-20261217-001").slack_ts
    clock.advance(minutes=5)
    c.receive(make_alert("PodCrashLooping", "fx", "2026-12-17T10:40:00Z"))
    clock.advance(seconds=121)
    await c.tick()
    await c.tick()  # the split incident is announced on the next tick
    i = next(n for n, h in enumerate(slack.headers()) if "split into INC-20261217-002" in h)
    assert slack.threads[i] == root1
    j = next(n for n, h in enumerate(slack.headers()) if h.startswith("🔴 [INC-20261217-002] OPENED"))
    assert slack.threads[j] is None  # a new root message: its own thread
    assert store.get_incident("INC-20261217-002").slack_ts not in (None, root1)


async def test_webhook_mode_has_no_alert_updates_or_uploads(settings, store, clock):
    c, inv, slack, _ = mk(settings, store, clock)
    c.receive(payload("mysql-down.json"))
    await c.tick()
    clock.advance(seconds=30)
    c.receive(payload("backend-cannot-reach.json"))
    await c.tick()
    assert slack.headers() == ["🔴 [INC-20261217-001] OPENED — investigating"]
    assert slack.updates == [] and slack.uploads == []


async def test_incident_from_before_threads_is_not_announced_again(settings, store, clock):
    c, inv, slack, _ = mkt(settings, store, clock)
    c.receive(payload("mysql-down.json"))
    store.mark_sent("INC-20261217-001", "opened", "2026-12-17T10:00:00Z")  # an older agent already posted OPENED
    await c.tick()
    assert not any(h.startswith("🔴") for h in slack.headers())
