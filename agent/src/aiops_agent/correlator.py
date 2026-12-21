"""Incident lifecycle (spec §4): COLLECTING -> INVESTIGATING -> MONITORING -> (FOLLOW_UP_*) -> CLOSED.

Alerts are stored when they arrive (the webhook answers at once); a tick loop every few seconds
moves incidents whose timers are due. All timers are absolute UTC timestamps in SQLite, so a
restart re-arms them, and the `sent` table keeps Slack posts from repeating.

Slack (agent 1.1.0): an incident is announced on the first tick after its first alert (seconds, not after the
2-minute window). With a bot token every later message is a reply in that incident's thread, new firing/resolved
alerts are batched into the thread each tick, the root message is edited to show the current state, and the
final incident Markdown is uploaded to the thread at CLOSED. With only a webhook: plain channel messages."""

from __future__ import annotations

import asyncio
import json
import logging
import time
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any, Callable, Protocol

from . import metrics as m
from .config import Settings
from .investigator import Result, first_message
from .rca import FOLLOWUP_SCHEMA, RCA_SCHEMA, index_entry, render_index_md, render_markdown, slug
from .redact import redact
from .sinks.slack import WEBHOOK
from .store import SEVERITY_RANK, Alert, Incident, Store, iso, parse
from .webhook import AMPayload, normalise_ts

log = logging.getLogger(__name__)


class SlackLike(Protocol):
    @property
    def threaded(self) -> bool: ...
    async def post(self, header: str, sections: list[str], *, thread_ts: str | None = None) -> str | None: ...
    async def update(self, ts: str, header: str, sections: list[str]) -> bool: ...
    async def upload(self, filename: str, content: str, *, thread_ts: str, title: str = "") -> bool: ...


class RepoLike(Protocol):
    async def commit(self, files: dict[str, str], message: str) -> bool: ...
    async def read_index(self) -> list[dict[str, Any]]: ...
    def file_url(self, path: str) -> str: ...
    @property
    def enabled(self) -> bool: ...


class InvestigatorLike(Protocol):
    async def run(self, inc_id: str, first_message: str, schema: dict[str, Any]) -> Result: ...


class Correlator:
    def __init__(self, settings: Settings, store: Store, investigator: InvestigatorLike, slack: SlackLike,
                 repo: RepoLike, clock: Callable[[], datetime], *, inline: bool = False) -> None:
        self.s = settings
        self.store = store
        self.inv = investigator
        self.slack = slack
        self.repo = repo
        self.clock = clock
        self.inline = inline  # tests: run investigations inside tick()
        self.running: dict[str, asyncio.Task[None]] = {}
        self._repo_lock = asyncio.Lock()

    # ------------------------------------------------------------------ intake
    def receive(self, payload: AMPayload) -> int:
        n = 0
        for a in payload.alerts:
            self._receive_one(a.status, a.fingerprint, a.startsAt, a.endsAt, a.labels, a.annotations)
            n += 1
        return n

    def _receive_one(self, status: str, fp: str, starts_at: str, ends_at: str | None, labels: dict[str, str],
                     annotations: dict[str, str]) -> None:
        now = self.clock()
        m.ALERTS_RECEIVED.labels(status=status).inc()
        name = labels.get("alertname", "unknown")
        ns = labels.get("namespace", "")
        existing = self.store.get_alert(fp, starts_at)
        if existing:  # Alertmanager re-send (group_interval/repeat_interval) or the resolved notification
            if status == "resolved" and existing.status != "resolved":
                self.store.update_alert(fp, starts_at, status="resolved", ends_at=normalise_ts(ends_at) or iso(now))
                if existing.incident_id:
                    self.store.add_timeline(existing.incident_id, iso(now), f"resolved: {name} {ns}".strip())
            return
        alert = Alert(fingerprint=fp, starts_at=starts_at, alertname=name, status=status,
                      severity=labels.get("severity", "none"), namespace=ns, labels=labels, annotations=annotations,
                      received_at=iso(now), ends_at=normalise_ts(ends_at) if status == "resolved" else None,
                      pending=0)
        if name.startswith("AIOps") or status == "resolved":
            # Own health alerts never open incidents (no self-investigation loop); a resolved alert we never
            # saw firing is recorded only.
            self.store.insert_alert(alert)
            return

        inc = self._joinable_incident(now)
        alert.pending = 1
        if inc is None:
            inc_id = self.store.next_incident_id(now)
            self.store.create_incident(Incident(
                id=inc_id, state="COLLECTING", status="investigating", severity=alert.severity, title="",
                opened_at=iso(now), collect_until=iso(now + timedelta(seconds=self.s.group_wait_seconds))))
            m.INCIDENTS.labels(state="COLLECTING").inc()
            log.info("incident created", extra={"incident_id": inc_id, "alert_fingerprint": fp})
            alert.incident_id = inc_id
            self.store.insert_alert(alert)
            self.store.add_timeline(inc_id, iso(now), f"firing: {name} {ns}".strip())
            return

        alert.incident_id = inc.id
        self.store.insert_alert(alert)
        self.store.add_timeline(inc.id, iso(now), f"firing: {name} {ns}".strip())
        if SEVERITY_RANK.get(alert.severity, 0) > SEVERITY_RANK.get(inc.severity, 0):
            self.store.update_incident(inc.id, severity=alert.severity)
        if inc.state == "MONITORING":
            self.store.update_incident(inc.id, state="FOLLOW_UP_COLLECTING",
                                       collect_until=iso(now + timedelta(seconds=self.s.group_wait_seconds)))
            m.INCIDENTS.labels(state="FOLLOW_UP_COLLECTING").inc()
        # COLLECTING / FOLLOW_UP_COLLECTING: joins the window. *_INVESTIGATING: queued (pending=1).

    def _joinable_incident(self, now: datetime) -> Incident | None:
        for inc in reversed(self.store.active_incidents()):  # the newest active incident
            cap = parse(inc.opened_at) + timedelta(hours=self.s.max_incident_hours)
            if inc.state == "MONITORING" and now >= cap:
                continue  # past its 6 h cap: a new alert starts a new incident
            return inc
        return None

    # ------------------------------------------------------------------ timers
    async def tick(self) -> None:
        for inc in self.store.active_incidents():
            if not self.store.was_sent(inc.id, "announced"):
                await self._announce(inc)
        for inc in self.store.active_incidents():
            await self._flush_updates(inc)
        now = self.clock()
        active = self.store.active_incidents()
        m.ACTIVE_INCIDENTS.set(len(active))
        for inc in active:
            due = parse(inc.collect_until)
            if inc.state in ("COLLECTING", "FOLLOW_UP_COLLECTING") and due and due <= now:
                await self._launch(inc, "initial" if inc.state == "COLLECTING" or inc.rca is None else "followup")
            elif inc.state in ("INVESTIGATING", "FOLLOW_UP_INVESTIGATING") and inc.id not in self.running:
                # after a restart: run it again (the OPENED message is not repeated)
                await self._launch(inc, "initial" if inc.state == "INVESTIGATING" else "followup")
            elif inc.state == "MONITORING" and parse(inc.watch_until) and parse(inc.watch_until) <= now:
                await self._close(inc)

    async def _launch(self, inc: Incident, kind: str) -> None:
        if inc.id in self.running:
            return
        if len(self.running) >= self.s.max_concurrent_investigations:
            return  # stays due; the next tick tries again
        state = "INVESTIGATING" if kind == "initial" else "FOLLOW_UP_INVESTIGATING"
        if inc.state != state:
            self.store.update_incident(inc.id, state=state)
            m.INCIDENTS.labels(state=state).inc()
        coro = self._investigate(inc.id) if kind == "initial" else self._follow_up(inc.id)
        if self.inline:
            await coro
            return
        task = asyncio.create_task(coro, name=f"investigate-{inc.id}")
        self.running[inc.id] = task
        task.add_done_callback(lambda _t, i=inc.id: self.running.pop(i, None))

    # ------------------------------------------------------------------ initial investigation
    async def _investigate(self, inc_id: str) -> None:
        inc = self.store.get_incident(inc_id)
        assert inc
        alerts = self.store.alerts_for(inc_id)
        self.store.mark_alerts_covered(inc_id)
        now = self.clock()
        if not inc.path:
            title = inc.title or (alerts[0].alertname if alerts else inc_id)
            path = f"incidents/{now:%Y}/{now:%m}/{inc_id}-{slug(title)}.md"
            self.store.update_incident(inc_id, path=path)
            inc = self.store.get_incident(inc_id)
            assert inc
        budget_spent = self.store.tokens_today(now) >= self.s.daily_token_budget
        m.BUDGET_EXHAUSTED.set(1 if budget_spent else 0)
        if self.store.mark_sent(inc_id, "opened", iso(now)):
            self.store.add_timeline(inc_id, iso(now), "incident opened; agent investigating")
            await self._commit(inc_id, "opened")
            if budget_spent:
                await self._say(inc_id, f"⏸️ [{inc_id}] Investigation skipped: daily token budget reached",
                                ["The alerts are recorded; the incident stays open for its watch window."])
            elif self.slack.threaded:
                await self._say(inc_id, f"🔎 [{inc_id}] Investigating {len(alerts)} alert(s)",
                                ["Read-only investigation (metrics, logs, traces, Kubernetes, dashboards, repos, past "
                                 "incidents); nothing is changed in the cluster. RCA in ~5-10 min, in this thread."])

        if budget_spent:
            await self._fail(inc_id, "investigation skipped: daily budget reached", post=False)
            return

        started = time.monotonic()
        try:
            result = await self.inv.run(inc_id, first_message(inc_id, now, [self._alert_view(a) for a in alerts]),
                                        RCA_SCHEMA)
        except Exception as e:  # noqa: BLE001
            log.exception("investigation crashed", extra={"incident_id": inc_id})
            result = Result(error=f"{type(e).__name__}")
        m.INVESTIGATION_DURATION.observe(time.monotonic() - started)

        if result.output is None:
            await self._fail(inc_id, result.error or "no result", model=result.model)
        else:
            rca = result.output
            now = self.clock()
            inc = self.store.get_incident(inc_id)
            assert inc
            self.store.update_incident(
                inc_id, rca_json=json.dumps(rca), title=rca["title"][:120], state="MONITORING", status="monitoring",
                rca_posted_at=iso(now), watch_until=iso(self._watch_until(inc, now)),
                model=result.model or self.s.bedrock_model_id)
            self.store.add_timeline(inc_id, iso(now), f"RCA posted (confidence {rca['confidence']})")
            m.INVESTIGATIONS.labels(result="ok" if not result.limited else "limited").inc()
            m.INCIDENTS.labels(state="MONITORING").inc()
            await self._commit(inc_id, "rca")
            inc = self.store.get_incident(inc_id)
            assert inc
            await self._post_rca(inc, result)
            await self._update_root(inc_id)
        self._requeue(inc_id)

    async def _fail(self, inc_id: str, reason: str, *, model: str = "", post: bool = True) -> None:
        now = self.clock()
        inc = self.store.get_incident(inc_id)
        assert inc
        self.store.update_incident(inc_id, state="MONITORING", status="investigation-failed",
                                   watch_until=iso(self._watch_until(inc, now)), model=model or inc.model)
        self.store.add_timeline(inc_id, iso(now), f"investigation failed: {reason}")
        m.INVESTIGATIONS.labels(result="failed").inc()
        await self._commit(inc_id, "investigation-failed")
        inc = self.store.get_incident(inc_id)
        assert inc
        if post:
            alerts = self.store.alerts_for(inc_id)
            dashboards = sorted({a.annotations.get("dashboard", "") for a in alerts} - {""})
            await self._say(
                inc_id, f"⚠️ [{inc_id}] INVESTIGATION FAILED — {reason}",
                [f"*Alerts:* {', '.join(sorted({a.alertname for a in alerts}))}",
                 ("*Dashboards:* " + ", ".join(f"{self.s.grafana_public_url}{d}" for d in dashboards))
                 if dashboards else "",
                 self._ref(inc_id, inc.path, "Evidence gathered so far"),
                 f"The incident stays open for {self.s.watch_minutes} min: a new alert retries the investigation."])
            await self._update_root(inc_id)

    def _requeue(self, inc_id: str) -> None:
        """Alerts that arrived during the investigation start one follow-up at once (no extra wait)."""
        if self.store.alerts_for(inc_id, pending=True):
            self.store.update_incident(inc_id, state="FOLLOW_UP_COLLECTING", collect_until=iso(self.clock()))

    def _watch_until(self, inc: Incident, now: datetime) -> datetime:
        cap = parse(inc.opened_at) + timedelta(hours=self.s.max_incident_hours)
        return min(now + timedelta(minutes=self.s.watch_minutes), cap)

    # ------------------------------------------------------------------ follow-up
    async def _follow_up(self, inc_id: str) -> None:
        inc = self.store.get_incident(inc_id)
        assert inc
        new_alerts = self.store.alerts_for(inc_id, pending=True)
        self.store.mark_alerts_covered(inc_id)
        if not new_alerts:  # e.g. restart after the follow-up was done
            self.store.update_incident(inc_id, state="MONITORING")
            return
        n = inc.followups + 1
        now = self.clock()
        md = await self._markdown(inc)
        started = time.monotonic()
        try:
            result = await self.inv.run(
                inc_id, first_message(inc_id, now, [self._alert_view(a) for a in new_alerts], rca_markdown=md,
                                      timeline=self.store.timeline(inc_id), followup_n=n), FOLLOWUP_SCHEMA)
        except Exception as e:  # noqa: BLE001
            log.exception("follow-up crashed", extra={"incident_id": inc_id})
            result = Result(error=type(e).__name__)
        m.INVESTIGATION_DURATION.observe(time.monotonic() - started)
        now = self.clock()
        inc = self.store.get_incident(inc_id)
        assert inc
        names = sorted({a.alertname for a in new_alerts})
        link = self._ref(inc_id, inc.path, "Incident file")

        if result.output is None:
            fu = {"at": iso(now), "alerts": names, "related": True, "related_confidence": 0.0,
                  "related_reason": "follow-up investigation failed", "summary": f"Failed: {result.error}",
                  "what_changed": "unknown"}
            self._save_followup(inc, fu, n, now, reset_watch=True)
            m.INVESTIGATIONS.labels(result="failed").inc()
            await self._commit(inc_id, f"follow-up {n}")
            await self._say(inc_id, f"⚠️ [{inc_id}] FOLLOW-UP {n} — investigation failed: {result.error}",
                            [f"*New alerts:* {', '.join(names)}", link])
            self._requeue(inc_id)
            return

        out = result.output
        fu = {"at": iso(now), "alerts": names, **out}
        m.INVESTIGATIONS.labels(result="ok" if not result.limited else "limited").inc()
        if not out["related"] and out["related_confidence"] >= self.s.split_confidence:
            new_id = self.store.next_incident_id(now)
            sev = max((a.severity for a in new_alerts), key=lambda x: SEVERITY_RANK.get(x, 0))
            self.store.create_incident(Incident(
                id=new_id, state="COLLECTING", status="investigating", severity=sev, title="", opened_at=iso(now),
                collect_until=iso(now + timedelta(seconds=self.s.group_wait_seconds)), parent_id=inc_id))
            self.store.move_alerts([(a.fingerprint, a.starts_at) for a in new_alerts], new_id)
            self.store.add_timeline(new_id, iso(now), f"split from {inc_id}: {out['related_reason']}")
            fu["split_into"] = new_id
            self._save_followup(inc, fu, n, now, reset_watch=False)
            await self._commit(inc_id, f"follow-up {n}")
            await self._say(
                inc_id, f"🔁 [{inc_id}] FOLLOW-UP {n} — not related, split into {new_id}",
                [f"*New alerts:* {', '.join(names)}",
                 f"*Why unrelated* (confidence {out['related_confidence']:.2f}): {out['related_reason']}",
                 f"{new_id} gets its own investigation"
                 + (" and its own thread." if self.slack.threaded else "."), link])
            await self._update_root(inc_id)
            return

        self._save_followup(inc, fu, n, now, reset_watch=True)
        await self._commit(inc_id, f"follow-up {n}")
        verdict = "same incident" if out["related"] else "probably unrelated (low confidence), kept here"
        sections = [f"*New alerts:* {', '.join(names)}",
                    f"*Related:* {verdict} — {out['related_reason']}",
                    f"*Summary:* {out['summary']}", f"*What changed:* {out['what_changed']}"]
        if out.get("root_cause_changed"):
            sections.append(f"*Revised root cause:* {out['revised_root_cause']}")
        sections += [self._remediation_text(out.get("remediation", [])), link]
        await self._say(inc_id, f"🔁 [{inc_id}] FOLLOW-UP {n}", sections)
        await self._update_root(inc_id)
        self._requeue(inc_id)

    def _save_followup(self, inc: Incident, fu: dict[str, Any], n: int, now: datetime, *, reset_watch: bool) -> None:
        fus = inc.followup_list + [fu]
        fields: dict[str, Any] = {"followups_json": json.dumps(fus), "followups": n, "state": "MONITORING"}
        if reset_watch:
            fields["watch_until"] = iso(self._watch_until(inc, now))
        self.store.update_incident(inc.id, **fields)
        self.store.add_timeline(inc.id, iso(now), f"follow-up {n}: {'related' if fu.get('related') else 'unrelated'}")

    # ------------------------------------------------------------------ close
    async def _close(self, inc: Incident) -> None:
        await self._flush_updates(inc)  # the last resolved alerts go into the thread before CLOSED
        now = self.clock()
        alerts = self.store.alerts_for(inc.id)
        firing = sorted({f"{a.alertname} ({a.namespace})" if a.namespace else a.alertname
                         for a in alerts if a.status == "firing"})
        status = "closed-still-firing" if firing else "closed"
        self.store.update_incident(inc.id, state="CLOSED", status=status, closed_at=iso(now))
        self.store.add_timeline(inc.id, iso(now), status)
        m.INCIDENTS.labels(state="CLOSED").inc()
        duration = now - parse(inc.opened_at)
        await self._commit(inc.id, "closed", closure=self._closure_text(status, firing, duration))
        inc2 = self.store.get_incident(inc.id)
        assert inc2
        link = self._ref(inc.id, inc2.path, "Incident file")
        mins = int(duration.total_seconds() // 60)
        if firing:
            await self._say(
                inc.id, f"⚠️ [{inc.id}] CLOSED — still firing: {', '.join(firing)}",
                [f"*{inc2.title or inc.id}* · open {mins} min · watch window over.",
                 "These alerts are still firing: the agent stops watching, *on-call please take a look*.",
                 link])
        else:
            await self._say(inc.id, f"✅ [{inc.id}] CLOSED", [
                f"*{inc2.title or inc.id}* · open {mins} min · all alerts resolved, nothing new for "
                f"{self.s.watch_minutes} min.", link])
        await self._update_root(inc.id)
        await self._upload_file(inc.id)

    @staticmethod
    def _closure_text(status: str, firing: list[str], duration: timedelta) -> str:
        mins = int(duration.total_seconds() // 60)
        if firing:
            return f"Closed after {mins} min with alerts still firing: {', '.join(firing)}. Needs a human."
        return f"Closed after {mins} min: all alerts resolved and no new alert during the watch window."

    # ------------------------------------------------------------------ rendering, repo, slack
    def _alert_view(self, a: Alert) -> dict[str, Any]:
        return {"alertname": a.alertname, "status": a.status, "severity": a.severity, "labels": a.labels,
                "annotations": a.annotations, "startsAt": a.starts_at, "endsAt": a.ends_at}

    async def _markdown(self, inc: Incident, closure: str | None = None) -> str:
        return render_markdown(inc, self.store.alerts_for(inc.id), self.store.timeline(inc.id),
                               self.s.grafana_public_url, inc.model or self.s.bedrock_model_id, closure)

    async def _commit(self, inc_id: str, what: str, closure: str | None = None) -> None:
        inc = self.store.get_incident(inc_id)
        assert inc and inc.path
        async with self._repo_lock:  # one writer: index.json is read-modify-write
            index = self._local_index()
            if self.repo.enabled:
                try:
                    index = await self.repo.read_index() or index
                except Exception:  # noqa: BLE001
                    log.warning("cannot read index.json from GitHub; using the local copy")
            entry = index_entry(inc, self.store.alerts_for(inc_id))
            index = [e for e in index if e.get("id") != inc_id] + [entry]
            index.sort(key=lambda e: e.get("opened", ""))
            files = {inc.path: await self._markdown(inc, closure),
                     "index.json": json.dumps(index, indent=1) + "\n",
                     "index.md": render_index_md(index, "")}
            self._write_local(files)  # always: /data/incidents-repo mirrors the incidents repo layout
            if self.repo.enabled:
                await self.repo.commit(files, f"{inc_id}: {what}")

    @property
    def local_repo(self) -> Path:
        return Path(self.s.data_dir) / "incidents-repo"

    def _local_index(self) -> list[dict[str, Any]]:
        try:
            return json.loads((self.local_repo / "index.json").read_text(encoding="utf-8"))
        except (FileNotFoundError, ValueError):
            return []

    def _write_local(self, files: dict[str, str]) -> None:
        for rel, text in files.items():
            dest = self.local_repo / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(redact(text, emails=self.s.redact_emails), encoding="utf-8")

    def _ref(self, inc_id: str, path: str | None, label: str) -> str:
        """How a Slack message points at the incident file: a GitHub link when the agent commits, otherwise
        where the file is (copied out with scripts/get-incidents.sh and committed by hand)."""
        if self.repo.enabled:
            return f"<{self.repo.file_url(path or '')}|{label}>"
        return f"{label}: `{path}` (copy with `scripts/get-incidents.sh`, then commit to {self.s.incidents_repo})"

    # ------------------------------------------------------------------ slack thread
    async def _announce(self, inc: Incident) -> None:
        """The incident's first Slack message, on the first tick after its first alert. With a bot token it is the
        root of the incident's thread."""
        now = self.clock()
        if not self.store.mark_sent(inc.id, "announced", iso(now)):
            return
        if self.store.was_sent(inc.id, "opened"):
            return  # announced by an agent before 1.1.0 (OPENED at investigation start): do not repeat it
        header, sections = self._root_content(inc)
        ts = await self.slack.post(header, sections)
        rows = self.store.timeline_since(inc.id, 0)
        self.store.update_incident(inc.id, slack_ts=ts, slack_cursor=rows[-1][0] if rows else 0)

    async def _flush_updates(self, inc: Incident) -> None:
        """New firing/resolved alerts since the last post, as one reply in the thread (threads only)."""
        inc = self.store.get_incident(inc.id) or inc
        if not self.slack.threaded or not inc.slack_ts or inc.slack_ts == WEBHOOK:
            return
        rows = self.store.timeline_since(inc.id, inc.slack_cursor)
        if not rows:
            return
        events = [e for _, _, e in rows if e.startswith(("firing:", "resolved:"))]
        if events:
            lines = [("🟥 " if e.startswith("firing:") else "🟩 ") + e for e in events[:30]]
            if len(events) > 30:
                lines.append(f"… and {len(events) - 30} more")
            if not await self.slack.post(f"📣 [{inc.id}] Alert update", ["\n".join(lines)], thread_ts=inc.slack_ts):
                return  # retried next tick
        self.store.update_incident(inc.id, slack_cursor=rows[-1][0])

    async def _say(self, inc_id: str, header: str, sections: list[str]) -> str | None:
        """A message about an incident: a reply in its thread when there is one, else a channel message."""
        inc = self.store.get_incident(inc_id)
        ts = inc.slack_ts if inc and self.slack.threaded and inc.slack_ts != WEBHOOK else None
        return await self.slack.post(header, sections, thread_ts=ts)

    def _root_content(self, inc: Incident) -> tuple[str, list[str]]:
        inc = self.store.get_incident(inc.id) or inc
        alerts = self.store.alerts_for(inc.id)
        lines = [f"• `{a.alertname}` {a.severity} {a.namespace} since {a.starts_at[:19]}Z" for a in alerts[:15]]
        if len(alerts) > 15:
            lines.append(f"… and {len(alerts) - 15} more")
        title = inc.title or inc.id
        if inc.state == "CLOSED":
            still = sorted({a.alertname for a in alerts if a.status == "firing"})
            header = (f"⚠️ [{inc.id}] CLOSED — still firing: {', '.join(still)}" if still
                      else f"✅ [{inc.id}] CLOSED — {title}")
        elif inc.status == "investigation-failed":
            header = f"⚠️ [{inc.id}] INVESTIGATION FAILED — watching"
        elif inc.rca:
            fu = f" · {inc.followups} follow-up(s)" if inc.followups else ""
            header = f"🧭 [{inc.id}] RCA — {title}{fu}"
        else:
            header = f"🔴 [{inc.id}] OPENED — investigating"
        extra = f"Split from {inc.parent_id}. " if inc.parent_id else ""
        tail = ("Updates, the RCA and (at close) the incident file are in this thread." if self.slack.threaded
                else f"Collecting related alerts for {self.s.group_wait_seconds} s, then the RCA (~5-10 min). "
                     "Read-only investigation; nothing is changed in the cluster.")
        return header, [f"*Severity:* {inc.severity} · *Alerts:* {len(alerts)}. {extra}", "\n".join(lines), tail]

    async def _update_root(self, inc_id: str) -> None:
        inc = self.store.get_incident(inc_id)
        if inc and self.slack.threaded and inc.slack_ts and inc.slack_ts != WEBHOOK:
            await self.slack.update(inc.slack_ts, *self._root_content(inc))

    async def _upload_file(self, inc_id: str) -> None:
        """The final incident Markdown, attached to the thread at CLOSED (download it and commit it as is)."""
        inc = self.store.get_incident(inc_id)
        if not (inc and inc.path and self.slack.threaded and inc.slack_ts and inc.slack_ts != WEBHOOK):
            return
        try:
            text = (self.local_repo / inc.path).read_text(encoding="utf-8")
        except OSError:
            return
        name = inc.path.rsplit("/", 1)[-1]
        if await self.slack.upload(name, text, thread_ts=inc.slack_ts, title=f"{inc.id} — {inc.title or 'incident'}"):
            self.store.add_timeline(inc_id, iso(self.clock()), f"incident file uploaded to Slack: {name}")

    async def _post_rca(self, inc: Incident, result: Result) -> None:
        rca = inc.rca or {}
        link = self._ref(inc.id, inc.path, "Full RCA")
        ev = []
        from .rca import explore_link
        for e in rca.get("evidence", [])[:3]:
            url = explore_link(self.s.grafana_public_url, e.get("datasource", "none"), e.get("query_or_ref", ""))
            ev.append(f"• {e['claim']}" + (f" (<{url}|Explore>)" if url else ""))
        # Bedrock reports the bare model name (claude-sonnet-5-5) for the profile ID (global.anthropic.claude-…)
        used = result.model or ""
        model_note = "" if not used or self.s.bedrock_model_id.endswith(used) else f" · model {used}"
        limited = f" · _limit reached: {result.limited}_" if result.limited else ""
        await self._say(inc.id, f"🧭 [{inc.id}] RCA — {rca.get('title', '')}", [
            f"*Summary:* {rca.get('summary', '')}",
            f"*Root cause* ({rca.get('root_cause_category', '')}): {rca.get('root_cause', '')}",
            ("*Evidence:*\n" + "\n".join(ev)) if ev else "",
            self._remediation_text(rca.get("remediation", [])),
            f"*Confidence:* {rca.get('confidence', '')}{model_note}{limited} · watching for "
            f"{self.s.watch_minutes} min",
            link])

    @staticmethod
    def _remediation_text(rem: list[dict[str, Any]]) -> str:
        if not rem:
            return ""
        lines = ["*Suggested remediation (not executed):*"]
        for i, r in enumerate(rem[:3], 1):
            lines.append(f"{i}. {r['action']} — `{r['command']}` (risk: {r['risk']})")
        return "\n".join(lines)
