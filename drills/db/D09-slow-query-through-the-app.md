# D09: Slow query through the app

**Owner:** expense

## Break

```bash
drills/db/debug-endpoints.sh on
drills/db/drill-curl.sh "/api/debug/slow-query?seconds=2" 150   # ~5 minutes, one 2-second call after another
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| backend p99 up, exemplar dots ~2 s | Expense / Request journey -> Exemplars | |
| trace: backend -> mysql2 `SELECT SLEEP(?)` 2 s | exemplar -> View trace | |
| backend line `db_ms` ~2000, same `trace_id` | `{namespace="expense", container="backend"} \| json \| db_ms > 1500` | |
| alert | `BackendDBTimeHigh` (MySQL's own time > 50 ms per statement over 2 min, for 1 min) | #expense-alerts, ~2-3 min (expected, confirm live) |
| slow log | Expense / MySQL -> Slow query log | **nothing** from this drill (see Explain) |

## Explain

Exemplar -> trace -> the backend's log line of **that** request (its `trace_id`): 2 s spent in MySQL,
seen from the app. `BackendDBTimeHigh` sees the same from MySQL's statement statistics.

**Why there is no slow-log entry.** `SELECT SLEEP(2)` takes 2 s but examines **0 rows**.
`min_examined_row_limit = 1000` (mysql-config) drops every statement that examines fewer rows, slow or
not. It is there to keep mysqld-exporter's own query (314 rows, every scrape) out of the slow log (D03).
A filter that removes noise can also hide something real: know what your filters drop before you trust
an empty result. For slow log -> trace (the **TraceID (SQL)** link), use D03: its query examines ~300k rows.

## Undo

Done when the calls end (~5 minutes); `drills/db/debug-endpoints.sh off`.
