# D01: Too many connections

**Owner:** expense (their database settings and their pool), platform informed

Before every DB drill: `drills/db/restore-mysql.sh save` (remembers the MySQL globals) and
`drills/db/reset-slow-log.sh`. Times below are estimates: check them on your cluster and correct.

## Break

```bash
drills/db/restore-mysql.sh save
drills/db/mysql-shell.sh -e "SET GLOBAL max_connections = 10"
kubectl apply -f drills/db/connections-hog.yaml
kubectl apply -f k8s/expense/loadtest/k6-smoke.yaml     # some traffic so the backend needs new connections
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| connected = max (10) | Expense / MySQL -> Connections used vs max_connections | flat line at the max |
| errors `max_connections` | Expense / MySQL -> Connection errors and aborts | > 0 |
| `db_errors_total{code="ER_CON_COUNT_ERROR"}` | Expense / MySQL -> DB errors by code | > 0 |
| backend log | Explore `{namespace="expense", container="backend"} \| json \| err_code="ER_CON_COUNT_ERROR"` | lines |
| traces | Explore -> Tempo `{ resource.service.name = "expense-backend" && status = error }` | error on the backend SERVER span (no mysql2 span: the pool never got a connection) |
| alerts | `MySQLConnectionsRefused` (critical, + e-mail), `MySQLConnectionsNearLimit` and `BackendDBErrors` **inhibited** | #expense-alerts, 1-2 min (expected, confirm live) |

## Explain

MySQL's limit is per server, the app's pool is per pod: 2 pods x DB_POOL_SIZE 10 = 20 > 10. One
"refused" alert pages; its effects are inhibited (Alertmanager UI -> tick "Inhibited").

## Undo

```bash
kubectl -n expense delete pod drill-d01-connections-hog
kubectl -n expense delete -f k8s/expense/loadtest/k6-smoke.yaml --ignore-not-found
drills/db/restore-mysql.sh
```
