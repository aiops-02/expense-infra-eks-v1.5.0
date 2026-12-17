# D15: Database up but unreachable

**Owner:** platform (the network), expense sees it first

## Break

```bash
drills/traces/netem.sh expense mysql-0 loss=100%
kubectl apply -f k8s/expense/loadtest/k6-smoke.yaml
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| `mysql_up` **stays 1** | Expense / MySQL | the exporter talks to MySQL over localhost |
| backend `ETIMEDOUT` | backend log, `db_errors_total{code="ETIMEDOUT"}` | |
| mysql2 / backend spans hang until the connect timeout (3 s) | Tempo | |
| alerts | `BackendCannotReachMySQL`, `BackendDBErrors`; **no** `MySQLDown` | #expense-alerts |

## Explain

UP is not reachable. That is why the log alert BackendCannotReachMySQL (v1.3.0) stays next to MySQLDown.

## Undo

`drills/traces/netem.sh --clear expense mysql-0`; delete the k6 smoke Job.
