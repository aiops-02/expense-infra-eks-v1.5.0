# D14: MySQL restart

**Owner:** expense

## Break

```bash
kubectl apply -f k8s/expense/loadtest/k6-smoke.yaml
kubectl -n expense delete pod mysql-0
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| uptime resets, `mysql_up` 0 -> 1, pool reconnects | Expense / MySQL | |
| backend `PROTOCOL_CONNECTION_LOST` / `ECONNREFUSED`; MySQL startup lines | Explore | |
| error spans for ~1 min | Tempo | |
| alerts | `MySQLRestarted` (and maybe `MySQLDown`); `BackendCannotReachMySQL`, `BackendDBErrors`, `ProbeFailed`, `PodNotReady` **inhibited** | #expense-alerts |

## Explain

Inhibition in action. Right after the restart the buffer pool is cold: compare the hit ratio with D13. The slow log starts empty (emptyDir: a new pod).

## Undo

`kubectl -n expense delete -f k8s/expense/loadtest/k6-smoke.yaml`. mysql-0 comes back by itself (same volume).
