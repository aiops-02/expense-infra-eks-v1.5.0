# Drills: break something, watch the right team get the alert

Each drill breaks one thing on purpose. You check three things: the alert fires, it lands in
the **right channel** (the namespace's owner), and it resolves after the undo.

- Run them **by hand from the workstation**, in the repo root (`git clone` this repo there).
  Terraform never manages them: `terraform plan` stays clean, except drills 07/08, which change
  Terraform-managed objects on purpose.
- Drills 01-12 run in namespace `expense` (owner: expense team → `#expense-alerts`).
  13-14 create namespaces **without** an owner → `#platform-alerts`. 15 kills a node.
  L1-L9 (`drills/logs/`) are about logs: see "Logs" below. T1-T10 (`drills/traces/`) about traces
  and latency, D01-D20 (`drills/db/`) about the database: see "Traces" and "Database" below, and the
  integrated matrix at the end.
- Every object has the label `drill: "true"`, a name `drill-<nn>-<name>` and small requests,
  so the cleanup below finds them all.
- Times are from applying the file to the Slack message: the alert's `for:` + the
  Alertmanager `group_wait` (10s). Class values: most `for:` are 1m, so a break shows within about
  2-3 minutes (README "Class timing vs production timing"). They are expected, not measured: confirm
  them live on your cluster and correct the tables if they differ.

## What to expect

| Drill | What it does | Expected alert(s) | Channel | ≈ fires |
| --- | --- | --- | --- | --- |
| [01-crashloop.yaml](01-crashloop.yaml) | Deployment busybox: `echo starting; sleep 5; echo "FATAL: DB_URL not set"; exit 1` | PodCrashLooping (later also DeploymentReplicasMismatch) | #expense-alerts | 1–2 min |
| [02-image-pull.yaml](02-image-pull.yaml) | image `joindevops/expense-backend:no-such-tag` | PodImagePullFailing | #expense-alerts | 1–2 min |
| [03-oomkilled.yaml](03-oomkilled.yaml) | `polinux/stress --vm 1 --vm-bytes 150M --vm-hang 0`, limit 64Mi | PodOOMKilled, then PodCrashLooping | #expense-alerts | 1 / 2 min |
| [04-missing-secret-key.yaml](04-missing-secret-key.yaml) | env from Secret `mysql-credentials` key `DOES_NOT_EXIST` | PodContainerConfigError | #expense-alerts | 1–2 min |
| [05-unschedulable.yaml](05-unschedulable.yaml) | cpu request `16` | PodUnschedulable | #expense-alerts | 1–2 min |
| [06-readiness-fail.yaml](06-readiness-fail.yaml) | nginx ×2, readinessProbe `GET /not-here` | PodNotReady, DeploymentReplicasMismatch | #expense-alerts | 1–2 min |
| [07-scale-backend-zero.md](07-scale-backend-zero.md) | `kubectl -n expense scale deploy/backend --replicas=0` | DeploymentScaledToZero, BackendDown (critical → e-mail), ProbeFailed | #expense-alerts | 1–2 min |
| [08-mysql-down.md](08-mysql-down.md) | `kubectl -n expense scale statefulset/mysql --replicas=0` | StatefulSetScaledToZero, MySQLDown (critical), backend PodNotReady, DeploymentReplicasMismatch, ProbeFailed | #expense-alerts | 1–2 min |
| [09-job-failed.yaml](09-job-failed.yaml) | Job busybox `exit 1`, `backoffLimit: 1` | JobFailed | #expense-alerts | ~1 min |
| [10-pvc-pending.yaml](10-pvc-pending.yaml) | PVC `storageClassName: gp3-typo` + Deployment mounting it | PodUnschedulable, PVCPending (later also DeploymentReplicasMismatch) | #expense-alerts | 1–2 min |
| [11-cpu-throttled.yaml](11-cpu-throttled.yaml) | `polinux/stress --cpu 1`, cpu limit 100m | ContainerCPUThrottled | #expense-alerts | 2–3 min |
| [12-memory-near-limit.yaml](12-memory-near-limit.yaml) | `polinux/stress --vm 1 --vm-bytes 58M --vm-hang 0`, limit 64Mi | ContainerMemoryNearLimit | #expense-alerts | 1–2 min |
| [13-unowned-namespace.yaml](13-unowned-namespace.yaml) | Namespace `sandbox-a` **without** `team` + the 01 crash loop in it | NamespaceWithoutOwner, PodCrashLooping (no team) | #platform-alerts | 1–2 min |
| [14-cluster-wide.md](14-cluster-wide.md) | `01` + `13` + the same crash loop in a second unowned namespace `sandbox-b` ([14-sandbox-b.yaml](14-sandbox-b.yaml)) | each owner its own; then ClusterWideImpact `[INCIDENT]` + platform e-mail | #expense-alerts, #platform-alerts | +1–2 min |
| [15-node-down.md](15-node-down.md) | Terminate the worker node **not** running `mysql-0` | NodeNotReady `[INCIDENT]` + e-mail; pod alerts on that node inhibited; BackendDown / SLO to #expense-alerts **only if** the app is really hurt | #platform-alerts | 1–2 min; node replaced in 3–5 min |

Slack titles show the route: `[FIRING] [expense] PodCrashLooping` (expense team),
`[FIRING] [platform] PodCrashLooping (sandbox-a)` (platform), `[INCIDENT] [FIRING] ClusterWideImpact`.
Critical alerts also go by e-mail: expense ones to `alert_email_expense`, platform ones to `alert_email_platform`.

Not paged on purpose (inhibition, kps values): `PodNotReady` while the same pod is crash-looping,
can't pull its image, can't be created or can't be scheduled; and every `Pod*` / `Container*`
alert of a node that is `NodeNotReady`. Team `Down` / SLO alerts are never inhibited.

## Where to look

Grafana → folder **Platform** → **Pod health** (namespace `expense`; for 13/14 pick All).

| Drill | Pod health panel | Command that shows the cause |
| --- | --- | --- |
| 01 | Now → Containers waiting, by reason (CrashLoopBackOff); Restarts | `kubectl -n expense logs deploy/drill-01-crashloop --previous` |
| 02 | Now → Containers waiting, by reason (ImagePullBackOff) | `kubectl -n expense describe pod drill-02-image-pull` (Events) |
| 03 | Now → Last termination reason (OOMKilled); Restarts | `kubectl -n expense describe pod drill-03-oomkilled` (Last State) |
| 04 | Now → Containers waiting, by reason (CreateContainerConfigError) | `kubectl -n expense describe pod drill-04-missing-secret-key` (Events) |
| 05 | Workloads → Unschedulable pods | `kubectl -n expense describe pod drill-05-unschedulable` (FailedScheduling) |
| 06 | Workloads → Not-ready pods; Deployments desired vs available | `kubectl -n expense describe pod -l app.kubernetes.io/name=drill-06-readiness-fail` |
| 07 | Workloads → Deployments desired vs available (backend 0 / 0) | `kubectl -n expense describe deploy backend` |
| 08 | Workloads → StatefulSets desired vs ready; Not-ready pods | `kubectl -n expense get pods,pvc` |
| 09 | Jobs & storage → Failed Jobs | `kubectl -n expense logs job/drill-09-job-failed` |
| 10 | Jobs & storage → PVC phase; Workloads → Unschedulable pods | `kubectl -n expense describe pvc drill-10-data` |
| 11 | Resources → CPU throttled % | `kubectl -n expense top pod drill-11-cpu-throttled` |
| 12 | Resources → Memory working set / limit % | `kubectl -n expense top pod drill-12-memory-near-limit` |
| 13 | Ownership → Namespace owners (sandbox-a: unowned); Firing by team | `kubectl get namespace -L team` |
| 14 | Ownership → Firing by team; Now → Firing alerts | `kubectl get pods -A -o wide \| grep -v -E 'Running\|Completed'` |
| 15 | Ownership → Nodes not ready; Now → Firing alerts (node column) | `kubectl describe node <node>` |

Alertmanager UI (`https://alertmanager.<your domain>`) shows every alert with its labels
(`team`, `namespace`, `node`) and, with "Inhibited" ticked, the ones that were held back.

## Logs (drills/logs/)

Nine drills about the log pipeline (Alloy -> Loki -> Grafana, Loki ruler -> Alertmanager). Same rules:
by hand from the workstation, label `drill: "true"`, names `drill-l<n>-<name>`. Log alerts route like
metric alerts: the expense team's LogQL rules carry `team: expense, namespace: expense` themselves
(the Operator's namespace enforcement does not apply to Loki rules); the pipeline's own alerts are
`team: platform`. Times: check them on your cluster and correct this table.

| Drill | What it does | Shows | Expected | Channel |
| --- | --- | --- | --- | --- |
| [L1-watch.md](logs/L1-watch.md) | `kubectl proxy` + `curl -sN '.../pods?watch=1'`; delete a backend pod | list + watch; a chunked HTTP answer; events only on change | ADDED/MODIFIED/DELETED at once, silence otherwise | - |
| [L2-files-on-node.md](logs/L2-files-on-node.md) | `kubectl debug node/<node>`: `ls /host/var/log/pods/...`; drill 01, list again | one file per container (frontend pod: `frontend` + `nginx-exporter`); `0.log`, `1.log` ... per restart; the UID in the folder name | as described | - |
| [L3-pod-replaced.md](logs/L3-pod-replaced.md) | note a backend pod, delete it, `kubectl logs <old>` fails | logs outlive pods; restart vs replacement | Explore shows the old pod's lines, including its `SIGTERM received ...` / `shutdown complete` messages | - |
| [L4-noisy-stream.yaml](logs/L4-noisy-stream.yaml) | pod `drill-l4-noisy` writes ~2.5 MB/s (cpu limit 200m) | per-stream limit, HTTP 429, retries | `LokiRejectingLogs` (reason `per_stream_rate_limit`); other logs keep flowing | #platform-alerts, 1–2 min |
| [L5-drop-rules.md](logs/L5-drop-rules.md) | frontend and backend: no probe lines; pod `drill-l5-probe-noise` | drop at the source (nginx `if=$loggable`, the backend's pino-http) vs in the pipeline (Alloy `stage.drop`, counted by reason) | Logging pipeline → "Lines dropped/s by reason": `health_checks` | - |
| [L6-mysql-down-logs.md](logs/L6-mysql-down-logs.md) | sign-in loop + scale mysql to 0; Explore `\| json \| err_code != ""` | metrics + logs; `err_code="ENOTFOUND"` as a field (headless Service with 0 pods: no address) | `MySQLDown` and `BackendCannotReachMySQL` (then `BackendErrorLogsHigh`, `FrontendServing5xx`) | #expense-alerts, 1–3 min |
| [L7-loki-down.md](logs/L7-loki-down.md) | scale Loki to 0 for 3 min, scale back | Alloy keeps its position and retries | `LokiDown`; after the restart the gap fills in Explore | #platform-alerts, 1–2 min |
| [L8-formats.md](logs/L8-formats.md) | the same "5xx" question as `\|= " 502 "` vs `\| json \| status >= 500`; `\| json \| __error__!=""`; MySQL with `\| pattern` | why structured logs; mixed streams; parsing what you can't change | the plain-text filter matches the wrong lines, the JSON one doesn't | - |
| [L9-follow-one-request.md](logs/L9-follow-one-request.md) | take `request_id` from a frontend JSON line (or the `X-Request-ID` response header), search `{namespace="expense"} \|= "<id>"` | one request across two hops, joined by nginx's `$request_id` | two lines, frontend and backend, same id | - |

Where to look: Grafana → **Platform / Logging pipeline** (Alloy per node, Loki ingest, storage, watch),
**Expense / Logs** (live logs, errors by route, MySQL errors by `err_code`, 5xx, slow requests, follow one
request, noisiest streams), **Explore → Loki**.
From **Platform / Pod health**, the `pod` column of the pod tables links to that pod's logs ("Logs").

## Traces (drills/traces/)

Ten drills about traces and the request latency breakdown (OTel SDK + nginx otel module -> Alloy ->
Tempo; exemplars; Expense / Request journey). Traffic: `k6 run -e DOMAIN=$DOMAIN load/journey.js`
(`source /etc/profile.d/expense.sh` first; k6 install: README). `netem.sh` adds delay or loss to one
pod (ephemeral netshoot container, `tc netem`); it stops with a message if the node's kernel has no
`sch_netem`. **Before T4, T6 and D15**, check every node once:

```bash
drills/traces/check-netem.sh        # <node>  OK | MISSING, per node; exit code 1 if any is missing
```

**If a node is MISSING** (fix documented, not applied: the node group's launch template is unchanged). On Amazon
Linux 2023 the extra kernel modules (sch_netem among them) are in the package `kernel-modules-extra`; EKS nodes
install only the base kernel modules. Install the package matching the running kernel through the node group's user
data, as a second part next to the existing `NodeConfig` in `terraform/eks.tf`:

```hcl
cloudinit_pre_nodeadm = [
  { content_type = "application/node.eks.aws", content = <<-EOT ... EOT },   # unchanged (maxPods)
  {
    content_type = "text/x-shellscript"
    content      = <<-EOT
      #!/bin/bash
      dnf install -y "kernel-modules-extra-$(uname -r)"
    EOT
  },
]
```

A user-data change makes a new launch template version, so `terraform apply` replaces the nodes one by one (pods
move; plan for a few minutes). Before relying on it, confirm on one node that the package holds the module:
`kubectl debug node/<node> -it --image=busybox:1.36 --profile=sysadmin -- chroot /host sh -c 'dnf -q repoquery -l "kernel-modules-extra-$(uname -r)" | grep sch_netem'`
(a path ending in `sch_netem.ko.xz` = yes). Then run `drills/traces/check-netem.sh` again.

Times: check them on your cluster and correct this table.

| Drill | What it does | Shows | Expected | Channel |
| --- | --- | --- | --- | --- |
| [T1-first-trace.md](traces/T1-first-trace.md) | add an expense, find its trace | spans, kinds, attributes, k8s.* resource from Alloy | nginx SERVER -> backend SERVER -> handler -> mysql2 CLIENT | - |
| [T2-follow-one-request.md](traces/T2-follow-one-request.md) | DevTools headers -> Loki -> trace -> logs -> `scripts/alb-request.sh` | every hop, every id | the numbers add up (§ breakdown) | - |
| [T3-broken-propagation.md](traces/T3-broken-propagation.md) | `proxy_set_header traceparent "";` instead of `propagate` | context not passed | two traces per request | - |
| [T4-db-network-delay.md](traces/T4-db-network-delay.md) | `netem.sh expense mysql-0 30` | network vs DB | mysql2 spans +30 ms, server time flat, `DBNetworkGapHigh` | #platform-alerts, ~3 min |
| [T5-db-server-slow.md](traces/T5-db-server-slow.md) | `LOCK TABLES expenses WRITE; DO SLEEP(90)` under load | same symptom, other owner | server time up, gap flat, `BackendDBTimeHigh` | #expense-alerts |
| [T6-backend-network-delay.md](traces/T6-backend-network-delay.md) | `netem.sh expense <frontend-pod> 40 <backend ClusterIP>` | nginx -> backend hop | nginx span - backend span ≈ 40 ms, `upstream_connect_time` up | - |
| [T7-sampling.md](traces/T7-sampling.md) | `split_clients` 10 % + `otel_trace $sampled` | head sampling | ~10 % of traces, fewer exemplars, the error trace likely missing | - |
| [T8-tempo-down.md](traces/T8-tempo-down.md) | scale Tempo to 0 for 5 min | spans are memory-only | `TempoDown`, `AlloyCannotSendSpans`; a gap in traces | #platform-alerts |
| [T9-internet-vs-cluster.md](traces/T9-internet-vs-cluster.md) | k6 from the workstation, then from a laptop | where the time really goes | same `server_app_ms`, bigger connect/TLS/waiting from the laptop | - |
| [T10-keepalive.md](traces/T10-keepalive.md) | `keepalive 16` to the backend | connection reuse | `upstream_connect_time` 0.000 | - |

Where to look: **Expense / Request journey** (segments, ALB, one request, exemplars, span metrics,
service graph), **Platform / Tracing pipeline**, **Explore → Tempo**. In Loki every line with a
`trace_id` has a **TraceID** link; MySQL slow-log lines have **TraceID (SQL)**.

## Database (drills/db/)

Twenty drills about MySQL and the backend's connection pool. Every file: **Break**, **Watch** (panel,
query, alert, channel), **Explain**, **Undo**, **Owner**. Helpers in `drills/db/`:

| Helper | What |
| --- | --- |
| `mysql-shell.sh` | root mysql shell in mysql-0 (password from the pod's env, never typed) |
| `restore-mysql.sh save` / `restore-mysql.sh` | remember / put back the MySQL globals a drill changes (and the D03 index) |
| `reset-slow-log.sh` | empty the slow log (truncate + `FLUSH SLOW LOGS`; no rotation in the lab) |
| `debug-endpoints.sh on\|off` | the backend's `/api/debug/*` drill endpoints (only reachable inside the cluster, and only with the `X-Debug-Token` header) |
| `drill-curl.sh <path> [n] [method] [pause]` | call a drill endpoint n times from a pod; the pod reads `DEBUG_TOKEN` from Secret `mysql-credentials` and sends it as `X-Debug-Token` (without it: 401) |
| `seed.yaml` / `unseed.yaml` | drill-user@lab.local with ~300k expenses (D03, D10, D12, D13) / remove it |
| `app-as-drill-user.sh list\|update [n]` | use the app as drill-user from a pod |
| `connections-hog.yaml`, `auth-fail.yaml` | D01, D02 |
| `gameday.sh`, `gameday-worksheet.md` | D19 |

Before a drill: `drills/db/restore-mysql.sh save` and `drills/db/reset-slow-log.sh`.

| Drill | Break | Expected alert(s) | Channel |
| --- | --- | --- | --- |
| [D01](db/D01-too-many-connections.md) | `max_connections=10` + 15 idle sessions | `MySQLConnectionsRefused` (critical); NearLimit + BackendDBErrors inhibited | #expense-alerts + e-mail |
| [D02](db/D02-auth-failures.md) | bad password every 0.5 s | `MySQLAuthFailures`, `MySQLAccessDeniedLogged` | #expense-alerts |
| [D03](db/D03-missing-index.md) | seed + index INVISIBLE + browse | `MySQLSlowQueriesHigh`, `MySQLSlowQueryLogged`, `BackendDBTimeHigh` | #expense-alerts |
| [D04](db/D04-row-lock-wait.md) | open transaction + app updates | `MySQLRowLockWaits`, `BackendDBErrors` | #expense-alerts |
| [D05](db/D05-deadlock.md) | two shells, opposite order | `MySQLDeadlocks`, `MySQLDeadlockLogged` | #expense-alerts |
| [D06](db/D06-pool-exhaustion.md) | `DB_POOL_SIZE=2` + k6 spike | `BackendDBPoolExhausted` (critical), `BackendDBPoolWaitHigh` | #expense-alerts + e-mail |
| [D07](db/D07-connection-leak.md) | leak 1 connection / 30 s | `BackendDBPoolWaitHigh` -> `BackendDBPoolExhausted` | #expense-alerts |
| [D08](db/D08-long-running-queries.md) | 6 x `SELECT SLEEP(120)` | `MySQLThreadsRunningHigh`, `MySQLLongRunningQuery` | #expense-alerts |
| [D09](db/D09-slow-query-through-the-app.md) | `slow-query?seconds=2` x150 (~5 min) | `BackendDBTimeHigh` (no slow-log entry: `SLEEP` examines 0 rows) | #expense-alerts |
| [D10](db/D10-n-plus-one.md) | `n-plus-one?n=150` x20 | none at first | - |
| [D11](db/D11-backend-cpu.md) | `cpu?ms=800` loop | `ContainerCPUThrottled` | #expense-alerts |
| [D12](db/D12-big-response.md) | k6 `SCENARIO=export` from a laptop through the ALB: `GET /api/expenses/export` (50,000 rows, ~4.2 MB CSV) | none (download time is not an outage) | - |
| [D13](db/D13-small-buffer-pool.md) | buffer pool 5 MB + browse | `MySQLBufferPoolHitLow` | #expense-alerts |
| [D14](db/D14-mysql-restart.md) | delete mysql-0 | `MySQLRestarted` (+ MySQLDown); backend effects inhibited | #expense-alerts |
| [D15](db/D15-db-unreachable.md) | `netem.sh expense mysql-0 loss=100%` | `BackendCannotReachMySQL`, `BackendDBErrors`; **no** MySQLDown | #expense-alerts |
| [D16](db/D16-disk-filling.md) | `fallocate` to 90 % | `PVCAlmostFull` | #expense-alerts |
| [D17](db/D17-app-errors.md) | `error` x50 | `BackendErrorLogsHigh` / burn rate; no DB alert | #expense-alerts |
| [D18](db/D18-wrong-app-password.md) | wrong `DB_PASSWORD` + restart | `PodNotReady`, `MySQLAuthFailures` | #expense-alerts |
| [D19](db/D19-game-day.md) | `gameday.sh`: one of D01 D03 D04 D06 D07 D09 D10 D13 D15 T4 T6 at random | whatever fires | - |
| [D20](db/D20-signup-burst.md) | k6 `SCENARIO=signup-burst`: N=1, then N=5 sign-ups at the same instant (bcrypt on one thread) | none (MySQL is fine) | - |

Inhibition (expense AlertmanagerConfig): while `MySQLDown` or `MySQLRestarted` fires, the backend's
follow-on alerts, `FrontendServing5xx`, `ProbeFailed` and `PodNotReady` in namespace expense are not
sent; while `MySQLConnectionsRefused` fires, `MySQLConnectionsNearLimit` and `BackendDBErrors` are not.
Alertmanager UI → tick "Inhibited" to see them.

Before a DB drill: `mysql-0` must be steady (`kubectl -n expense get pod mysql-0`: no recent restart). An
OOM restart of the `mysql` container fires `MySQLRestarted` and `PodOOMKilled` (the signal for this
failure: Pod health → last termination reason OOMKilled), and it resets every MySQL counter the drills
read. Don't start a drill while it is restarting; wait for `[RESOLVED]`. The container requests 768Mi
and is limited to 1536Mi (`k8s/expense/app/mysql.yaml`; peaks of ~0.5 GiB under the k6 journey were
OOMKilled at the old 512Mi limit).

## Run one

```bash
kubectl apply -f drills/01-crashloop.yaml
kubectl -n expense get pods -l drill=true -w     # watch it break
# ... wait for the Slack message, look at the dashboard ...
kubectl delete -f drills/01-crashloop.yaml       # undo: the alert resolves ([RESOLVED] message)
```

## Clean up everything

```bash
kubectl -n expense delete deploy,job,pod,pvc -l drill=true      # also drill-l4-noisy, drill-l5-probe-noise
kubectl delete namespace sandbox-a sandbox-b --ignore-not-found
kubectl -n expense scale deploy/backend --replicas=2       # if drill 07 was left running
kubectl -n expense scale statefulset/mysql --replicas=1    # if drill 08 was left running
kubectl -n monitoring scale statefulset/loki --replicas=1  # if drill L7 was left running
kubectl -n default get pods -o name | grep node-debugger | xargs -r kubectl -n default delete   # drill L2
kubectl -n monitoring scale statefulset/tempo --replicas=1 # if drill T8 was left running
drills/traces/netem.sh --clear expense mysql-0             # T4, D15 (and the frontend pod for T6)
drills/db/debug-endpoints.sh off                           # D07, D09-D11, D17
kubectl -n expense set env deploy/backend DB_POOL_SIZE=10  # D06
drills/db/restore-mysql.sh                                 # SET GLOBAL values, the D03 index
kubectl -n expense delete job drill-db-seed --ignore-not-found && kubectl apply -f drills/db/unseed.yaml
drills/db/gameday.sh --undo                                # if a game day is running
```

`terraform plan` (laptop) must say **No changes** afterwards.

## Integrated drill matrix

Every drill of the repo. M = metrics, L = logs, T = traces, E = exemplars. **○ = expected, not yet
seen live; replace with ✓ only after you saw the signal on the cluster** (and correct the row if it
behaves differently). The guide uses this table as the session plan.

| Drill | What breaks | M | L | T | E | Alert(s) | Channel | Owner | Dashboard |
| --- | --- | :-: | :-: | :-: | :-: | --- | --- | --- | --- |
| 01 | crash loop | ○ | ○ |  |  | PodCrashLooping | #expense-alerts | expense | Pod health |
| 02 | image pull | ○ |  |  |  | PodImagePullFailing | #expense-alerts | expense | Pod health |
| 03 | OOMKilled | ○ |  |  |  | PodOOMKilled | #expense-alerts | expense | Pod health |
| 04 | missing Secret key | ○ |  |  |  | PodContainerConfigError | #expense-alerts | expense | Pod health |
| 05 | unschedulable | ○ |  |  |  | PodUnschedulable | #expense-alerts | expense | Pod health |
| 06 | readiness fails | ○ |  |  |  | PodNotReady | #expense-alerts | expense | Pod health |
| 07 | backend scaled to 0 | ○ | ○ |  |  | DeploymentScaledToZero, BackendDown, ProbeFailed | #expense-alerts | expense | Pod health, SLO |
| 08 | MySQL scaled to 0 | ○ | ○ | ○ |  | MySQLDown (effects inhibited) | #expense-alerts | expense | Pod health, Expense / MySQL |
| 09 | Job failed | ○ | ○ |  |  | JobFailed | #expense-alerts | expense | Pod health |
| 10 | PVC pending | ○ |  |  |  | PVCPending | #expense-alerts | expense | Pod health |
| 11 | CPU throttled | ○ |  |  |  | ContainerCPUThrottled | #expense-alerts | expense | Pod health |
| 12 | memory near limit | ○ |  |  |  | ContainerMemoryNearLimit | #expense-alerts | expense | Pod health |
| 13 | unowned namespace | ○ |  |  |  | NamespaceWithoutOwner | #platform-alerts | platform | Pod health |
| 14 | cluster-wide | ○ |  |  |  | ClusterWideImpact | #platform-alerts | platform | Pod health |
| 15 | node down | ○ |  |  |  | NodeNotReady | #platform-alerts | platform | Pod health, Node USE |
| L1 | watch API |  |  |  |  | - | - | - | - |
| L2 | log files on the node |  | ○ |  |  | - | - | - | - |
| L3 | pod replaced |  | ○ |  |  | - | - | - | Expense / Logs |
| L4 | noisy stream | ○ | ○ |  |  | LokiRejectingLogs | #platform-alerts | platform | Logging pipeline |
| L5 | drop rules | ○ | ○ |  |  | - | - | platform | Logging pipeline |
| L6 | MySQL down (logs) | ○ | ○ |  |  | MySQLDown, BackendCannotReachMySQL | #expense-alerts | expense | Expense / Logs |
| L7 | Loki down | ○ | ○ |  |  | LokiDown | #platform-alerts | platform | Logging pipeline |
| L8 | log formats |  | ○ |  |  | - | - | - | Explore |
| L9 | follow one request (logs) |  | ○ |  |  | - | - | - | Expense / Logs |
| T1 | first trace |  |  | ○ |  | - | - | - | Explore |
| T2 | follow one request (all hops) | ○ | ○ | ○ |  | - | - | - | Request journey |
| T3 | broken propagation |  | ○ | ○ |  | - | - | expense | Explore |
| T4 | delay to MySQL | ○ | ○ | ○ | ○ | DBNetworkGapHigh | #platform-alerts | platform | Request journey |
| T5 | MySQL itself slow | ○ |  | ○ | ○ | BackendDBTimeHigh | #expense-alerts | expense | Request journey, Expense / MySQL |
| T6 | delay nginx -> backend | ○ | ○ | ○ |  | - | - | platform | Request journey |
| T7 | head sampling | ○ |  | ○ | ○ | - | - | expense | Request journey |
| T8 | Tempo down | ○ |  | ○ |  | TempoDown, AlloyCannotSendSpans | #platform-alerts | platform | Tracing pipeline |
| T9 | internet vs cluster | ○ |  |  |  | - | - | - | k6 summary |
| T10 | keepalive | ○ | ○ |  |  | - | - | expense | Request journey |
| D01 | too many connections | ○ | ○ | ○ |  | MySQLConnectionsRefused (NearLimit, BackendDBErrors inhibited) | #expense-alerts | expense | Expense / MySQL |
| D02 | wrong password (brute force) | ○ | ○ |  |  | MySQLAuthFailures, MySQLAccessDeniedLogged | #expense-alerts | expense | Expense / MySQL |
| D03 | missing index | ○ | ○ | ○ | ○ | MySQLSlowQueriesHigh, MySQLSlowQueryLogged, BackendDBTimeHigh | #expense-alerts | expense | Expense / MySQL |
| D04 | row lock wait | ○ | ○ | ○ |  | MySQLRowLockWaits, BackendDBErrors | #expense-alerts | expense | Expense / MySQL |
| D05 | deadlock | ○ | ○ |  |  | MySQLDeadlocks, MySQLDeadlockLogged | #expense-alerts | expense | Expense / MySQL |
| D06 | pool exhaustion | ○ | ○ | ○ | ○ | BackendDBPoolExhausted, BackendDBPoolWaitHigh | #expense-alerts | expense | Expense / MySQL |
| D07 | connection leak | ○ | ○ | ○ |  | BackendDBPoolWaitHigh -> BackendDBPoolExhausted | #expense-alerts | expense | Expense / MySQL |
| D08 | long-running queries | ○ |  |  |  | MySQLThreadsRunningHigh, MySQLLongRunningQuery | #expense-alerts | expense | Expense / MySQL |
| D09 | slow query via the app | ○ | ○ | ○ | ○ | BackendDBTimeHigh | #expense-alerts | expense | Request journey, Expense / MySQL |
| D10 | N+1 queries | ○ | ○ | ○ |  | none at first | - | expense | Expense / MySQL |
| D11 | backend CPU | ○ | ○ | ○ |  | ContainerCPUThrottled | #expense-alerts | expense | Request journey |
| D12 | big response through the ALB (export) | ○ | ○ | ○ | ○ | - | - | expense | Request journey, k6 summary |
| D13 | small buffer pool | ○ | ○ | ○ |  | MySQLBufferPoolHitLow | #expense-alerts | expense | Expense / MySQL |
| D14 | MySQL restart | ○ | ○ | ○ |  | MySQLRestarted (effects inhibited) | #expense-alerts | expense | Expense / MySQL |
| D15 | DB up but unreachable | ○ | ○ | ○ |  | BackendCannotReachMySQL, BackendDBErrors | #expense-alerts | platform (network) | Expense / MySQL |
| D16 | disk filling | ○ |  |  |  | PVCAlmostFull | #expense-alerts | expense | Expense / MySQL |
| D17 | app errors, DB fine | ○ | ○ | ○ |  | BackendErrorLogsHigh, burn rate | #expense-alerts | expense | Expense / Logs, SLO |
| D18 | wrong DB password in the app | ○ | ○ |  |  | PodNotReady, MySQLAuthFailures | #expense-alerts | expense | Pod health, Expense / MySQL |
| D19 | game day | ○ | ○ | ○ | ○ | whatever fires | - | the evidence decides | all |
| D20 | CPU-heavy work on one thread (sign-up burst) | ○ | ○ | ○ | ○ | none | - | expense | Request journey, Pod health, Explore (Tempo) |

### How to investigate

1. **Alert**: what fired, which team, what is inhibited (Alertmanager UI). Its `dashboard` link.
2. **Dashboard**: which segment / panel moved (Request journey, Expense / MySQL, Pod health).
3. **Exemplar or Loki**: a dot on the slow percentile, or the error lines (`| json | err_code != ""`).
4. **Trace**: which span is long or failing; a gap = uninstrumented waiting (pool).
5. **Slow log / error log**: the exact statement (TraceID (SQL) joins it to the trace), lock and deadlock reports.
6. **kubectl / SQL**: confirm and fix (`describe`, `logs --previous`, `SHOW PROCESSLIST`, `EXPLAIN`, `KILL QUERY`).
