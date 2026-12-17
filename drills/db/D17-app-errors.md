# D17: App errors without DB trouble

**Owner:** expense

## Break

```bash
drills/db/debug-endpoints.sh on
drills/db/drill-curl.sh "/api/debug/error" 50
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| 5xx rate, SLO burn | Expense SLO dashboard | |
| backend `level="error"` lines, `err_code=DRILL_ERROR` | Expense / Logs | |
| error spans with an exception event | Tempo `{ status = error }` | |
| alerts | `BackendErrorLogsHigh`, maybe `BackendHighErrorRate` / burn rate; **no** DB alert | #expense-alerts |

## Explain

Symptom alerts fire, no database alert: the database is not always guilty. (The calls come from inside the cluster, so `FrontendServing5xx` stays quiet: nginx never saw them.)

## Undo

`drills/db/debug-endpoints.sh off`.
