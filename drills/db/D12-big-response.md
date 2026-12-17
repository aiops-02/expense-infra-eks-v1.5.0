# D12: Big response: server time is not user time

**Owner:** expense (the size of its responses); the download itself is the network, nobody's bug

A real route, through the ALB, from outside AWS: `GET /api/expenses/export` returns every expense of
the signed-in user (JSON, or CSV with `?format=csv`), capped at 50,000 rows. drill-user (the seed) has
~300,000, so the export is always the full 50,000: ~4.2 MB as CSV, ~12 MB as JSON. No debug endpoint,
no port-forward: the request is traced from nginx like any user request.

Times and sizes below are estimates: check them on your cluster and correct.

## Before

```bash
drills/db/restore-mysql.sh                 # the D03 index visible again, if D03 ran before
kubectl apply -f drills/db/seed.yaml && kubectl -n expense logs -f job/drill-db-seed   # once; ~300k rows
drills/db/reset-slow-log.sh
```

## Break

From the **laptop** (a real internet path; k6 install: README "Load test"):

```bash
k6 run -e DOMAIN=<domain> -e SCENARIO=export load/journey.js                 # CSV, 1 VU, 2 minutes
k6 run -e DOMAIN=<domain> -e SCENARIO=export -e FORMAT=json load/journey.js  # optional: the 12 MB JSON
```

Then the same from the **workstation** (inside AWS, next to the ALB) for contrast.

One request by hand, to follow it everywhere (laptop, Git Bash):

```bash
curl -s -c /tmp/d12.jar -H 'Content-Type: application/json' \
  -d '{"email":"drill-user@lab.local","password":"DrillUser@12345"}' "https://expense.$DOMAIN/api/auth/signin" >/dev/null
curl -s -b /tmp/d12.jar -o /tmp/expenses.csv -D /tmp/d12.headers \
  -w 'bytes %{size_download}  first byte %{time_starttransfer}s  total %{time_total}s\n' \
  "https://expense.$DOMAIN/api/expenses/export?format=csv"
grep -iE '^(x-request-id|x-amzn-trace-id|server-timing|x-export-truncated):' /tmp/d12.headers
```

One VU on purpose: the backend builds each export in memory (pod limit 256Mi; one JSON export
adds roughly 50-100 MB while it is built). More parallel JSON exports can OOM-kill the pod: that
would be a different drill (03).

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| `http_req_receiving` vs `server_app_ms` | k6 summary | server ~1-2 s for 50,001 rows (1.6 s measured against a local MySQL 8.4); receiving from a laptop grows with the size and your bandwidth (JSON, ~11 MB, makes the contrast clearer); from the workstation receiving is small |
| `export_body_kb` | k6 summary | ~4,150 (CSV) / ~11,300 (JSON) |
| `body_bytes_sent`, `request_time`, `upstream_response_time` | `{namespace="expense", container="frontend"} \| json \| uri="/api/expenses/export"` | millions of bytes; `request_time` ≥ `upstream_response_time` |
| backend line: `responseTime`, `db_ms`, `db_queries: 1` | `{namespace="expense", container="backend"} \| json \| route="/api/expenses/export"` | `db_ms` is most of `responseTime` |
| ALB: `target_processing_time` vs the client's total; `sent_bytes` | `scripts/alb-request.sh "<X-Amzn-Trace-Id>"` (~5 min later) | target time ≈ the server's time; the client's total (curl `time_total`, k6 duration) much larger: the download is not in any ALB time |
| the trace | Explore -> Tempo, `{ name = "GET /api/expenses/export" }`, or the TraceID link of the nginx line | nginx SERVER -> backend SERVER -> request handler -> **one long mysql2 span** (50,001 rows) |
| slow log | Expense / MySQL -> Top slow queries | an entry with `Rows_sent: 50001` **if** the query took over 0.5 s (`long_query_time`); its TraceID (SQL) opens the export trace |
| latency panels | Expense / Request journey -> Backend p99 by route | `/api/expenses/export` far above the other routes, exemplar dots open its traces |
| alerts | none expected | a big, slow-to-download response is not an outage |

## Explain

Three clocks for one request:

1. **The server** (backend span, `responseTime`, `Server-Timing app`): run the query, build the body,
   hand it to the socket. About 1-2 s here, almost all of it the one query (`db_ms`).
2. **The ALB** (`target_processing_time`): until the first response byte came back from nginx. Close
   to the server's time. `response_processing_time` ends when the ALB *starts* sending to the client.
3. **The user** (k6 duration, curl `time_total`, DevTools "Content Download"): plus the download of
   several MB over the internet. That is `http_req_receiving`, and it is network: a fast server can
   still be slow for the user.

With a big body nginx's `request_time` (until the last byte went to the ALB) can exceed the ALB's
`target_processing_time` (first byte): the "ALB -> frontend pod" formula of the breakdown goes
negative here, as the README warns. Fixes belong to the app team: paginate, compress, or export in
the background. MySQL's `Query_time` in the slow log includes sending the 50,001 rows to the backend.

## Undo

Nothing to undo: the export is a normal route. Optionally `kubectl apply -f drills/db/unseed.yaml`
when the database drills are done.
