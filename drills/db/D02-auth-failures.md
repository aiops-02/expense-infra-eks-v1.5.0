# D02: Wrong password (brute force)

**Owner:** expense (their database), security informed

## Break

```bash
kubectl apply -f drills/db/auth-fail.yaml
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| aborted connects /s ~2 | Expense / MySQL -> Connection errors and aborts | |
| `Access denied for user 'expense'@'<ip>'` | Expense / MySQL -> Error log; `{namespace="expense", container="mysql"} \|= "Access denied"` | 2 lines/s |
| who: the host in the line | `kubectl get pods -A -o wide \| grep <ip>` | drill-d02-auth-fail |
| alerts | `MySQLAuthFailures`, `MySQLAccessDeniedLogged` | #expense-alerts, 1-2 min (expected, confirm live) |

## Explain

Not our app (no trace, no backend errors): security signals live in the DB's own logs. The metric
says "how many", the log line says who and from where.

## Undo

```bash
kubectl -n expense delete pod drill-d02-auth-fail
```
