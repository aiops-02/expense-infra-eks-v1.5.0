# D11: Backend CPU

**Owner:** expense

## Break

```bash
drills/db/debug-endpoints.sh on
drills/db/drill-curl.sh "/api/debug/cpu?ms=800" 200 GET 1
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| backend CPU, throttling | Platform / Pod health -> CPU throttled % | |
| `responseTime` high, `db_ms` ~0 | backend log | |
| backend span long, no children | Tempo | |
| journey | Expense / Request journey | "backend code" grows, DB segments flat |
| alerts | `ContainerCPUThrottled` (v1.3) if it runs ~2-3 min (expected, confirm live) | #expense-alerts |

## Explain

Server time without the database: the code itself (or the CPU limit) is the problem.

## Undo

`drills/db/debug-endpoints.sh off`.
