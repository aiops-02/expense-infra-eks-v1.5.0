# D10: N+1 queries

**Owner:** expense (their code)

## Break

```bash
drills/db/debug-endpoints.sh on
drills/db/drill-curl.sh "/api/debug/n-plus-one?n=150" 20
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| queries /s up, each query fast | Expense / MySQL -> Statements /s; DB query p95 flat | |
| backend latency up | Expense / Request journey | |
| `db_queries=150` | Expense / MySQL -> Queries per request | |
| 150 mysql2 spans in one trace | Tempo | a "staircase" of tiny spans |
| alerts | none at first | discuss: which alert SHOULD catch this? |

## Explain

No single slow query, so no slow log and no DB alert. Only the trace (or db_queries per request)
shows the pattern. The fix is in code: one query with `IN (...)` or a JOIN.

## Undo

`drills/db/debug-endpoints.sh off`.
