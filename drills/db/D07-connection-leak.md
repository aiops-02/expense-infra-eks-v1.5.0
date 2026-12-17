# D07: Connection leak

**Owner:** expense (their code)

## Break

```bash
drills/db/debug-endpoints.sh on
drills/db/drill-curl.sh "/api/debug/leak?count=1" 10 POST 30      # one more leaked connection every 30 s
```
The leak endpoint takes a connection from the pool of the pod that answers and never gives it
back (the Service spreads the calls over both pods).

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| in use climbs step by step, idle -> 0, then waiting | Expense / MySQL -> Backend pool | a staircase |
| `db_wait_ms` grows | backend log, Request journey -> pool wait | |
| trace gaps grow | Tempo | |
| alerts | `BackendDBPoolWaitHigh`, later `BackendDBPoolExhausted` | #expense-alerts |

## Explain

Slow leaks need trend panels, not only thresholds: the alert comes late, the staircase is visible
early. `drills/db/drill-curl.sh /api/debug/release 1 POST` gives them back (on the pod that answers;
the script sends the `X-Debug-Token` header); a restart always does.

## Undo

```bash
kubectl -n expense rollout restart deploy/backend
drills/db/debug-endpoints.sh off
```
