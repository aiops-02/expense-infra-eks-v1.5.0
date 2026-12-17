# Drill L6: MySQL down, seen in metrics AND in logs

Drill 08 again, this time with traffic, so the backend writes what it sees. Metrics say **that**
MySQL is down; the backend's log lines say **what the users got**.

Workstation, terminal 1: a sign-in attempt every half second through the public URL (wrong password
on purpose: with a working database it is a 401, and it always queries the database first):

```bash
source /etc/profile.d/expense.sh     # DOMAIN
while true; do
  curl -s -o /dev/null -w '%{http_code} ' -X POST "https://expense.$DOMAIN/api/auth/signin" \
    -H 'content-type: application/json' -d '{"email":"drill@example.com","password":"not-the-password"}'
  sleep 0.5
done
```

You see `401 401 401 ...`. Terminal 2:

```bash
kubectl -n expense scale statefulset/mysql --replicas=0
```

Terminal 1 changes to `500` (the backend can't reach the database) and, within about 30 s, to `502`/`503`
(the backend's readiness probe failed, its pods left the Service, nginx has no upstream).

Grafana → Explore → Loki. Every failed request is **one** JSON line; the error code is a field:

```logql
{namespace="expense", container="backend"} | json | err_code != ""
```

Open a line (Log details): `err_code`, `err_message`, `route`, `res_statusCode`, `request_id`,
`db_host`. `| json` flattens nested keys with `_`: `err.code` → `err_code`, `res.statusCode` →
`res_statusCode`. One line per request, as a short table:

```logql
{namespace="expense", container="backend"} | json | err_code != ""
  | line_format "{{.err_code}} {{.req_method}} {{.route}} {{.request_id}}"
```

```text
ENOTFOUND POST /api/auth/signin 9b1e4d7c2a5f48e3b6d0c8a1f2e3d4c5
```

**Why `ENOTFOUND` and not `ECONNREFUSED`:** `mysql` is a headless Service. Its DNS name resolves
straight to the pod IPs; with 0 pods there is no address at all, so the lookup itself fails
(`getaddrinfo ENOTFOUND mysql`) before any connection is tried. `ECONNREFUSED` (a pod that is there
but not listening) and `PROTOCOL_CONNECTION_LOST` (a pooled connection cut while MySQL stops) show
up in the first seconds. Count them by code:

```logql
sum by (err_code) (count_over_time({namespace="expense", container="backend"} | json | err_code != "" [1m]))
```

The rule `BackendCannotReachMySQL` (`k8s/expense/monitoring/loki-rules.yaml`) is
`| json | err_code=~"ENOTFOUND|ECONNREFUSED|ETIMEDOUT|PROTOCOL_CONNECTION_LOST"`; if your cluster
shows a different code, add it there. Take one `request_id` from these lines into drill L9.

| Expect | Source | Channel | ≈ fires |
| --- | --- | --- | --- |
| `MySQLDown` (critical, + e-mail) | Prometheus (`mysql_up` gone) | #expense-alerts | 1–2 min |
| `BackendCannotReachMySQL` (critical, + e-mail; Slack shows the LogQL) | Loki ruler (backend `err_code`) | #expense-alerts | 2–3 min |
| `BackendErrorLogsHigh` (warning) | Loki ruler (`level="error"`, > 10 in 2 min) | #expense-alerts | 2–3 min (expected, confirm live) |
| `FrontendServing5xx` (warning) | Loki ruler (frontend JSON `status >= 500`) | #expense-alerts | 2–3 min (expected, confirm live) |
| `StatefulSetScaledToZero`, `ProbeFailed`, backend `PodNotReady` ... | Prometheus (drill 08) | #expense-alerts | 1–2 min (expected, confirm live) |

`BackendCannotReachMySQL` needs requests: without the loop the backend logs nothing (its probes
are not logged) and only the metric alerts fire. After the first ~30 s the backend gets no more traffic,
so its error lines stop; the 2-minute window keeps the alert up a little longer, then it resolves
while MySQL is still down. Metrics and logs answer different questions.

Look: Grafana → Expense / Logs → "MySQL errors / min by err_code", "Backend errors / min by route",
"Error lines / min by container";
Platform → Pod health → StatefulSets.

Undo:

```bash
kubectl -n expense scale statefulset/mysql --replicas=1
# terminal 1: back to 401; then Ctrl-C
```
