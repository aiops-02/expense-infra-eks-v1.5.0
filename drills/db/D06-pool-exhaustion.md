# D06: Pool exhaustion under load

**Owner:** expense (their pool size)

## Break

```bash
kubectl -n expense set env deploy/backend DB_POOL_SIZE=2
kubectl -n expense rollout status deploy/backend
kubectl apply -f k8s/expense/loadtest/k6-spike.yaml
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| pool in use = 2 = size, waiting > 0 | Expense / MySQL -> Backend pool | |
| pool acquire p95 up, with exemplars | Expense / MySQL -> Pool acquire p95 | dots -> trace |
| MySQL connections | Expense / MySQL -> Connections used | **low** (4) |
| backend log | `db_wait_ms` high, `db_ms` small | Expense / Request journey -> pool wait segment |
| trace | backend span with a **gap before** the mysql2 span | |
| alerts | `BackendDBPoolExhausted` (critical), `BackendDBPoolWaitHigh` | #expense-alerts, 2-3 min (expected, confirm live) |

## Explain

The database is fine, the app queues for its own pool. A gap in a trace = time nobody
instrumented: here, waiting for a pool connection (no span for it; db_wait_ms and
db_pool_acquire_seconds measure it).

## Undo

```bash
kubectl -n expense delete -f k8s/expense/loadtest/k6-spike.yaml --ignore-not-found
kubectl -n expense set env deploy/backend DB_POOL_SIZE=10      # or terraform apply
```
