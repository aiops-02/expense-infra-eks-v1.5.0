# Drill 08: MySQL down (StatefulSet scaled to 0)

The database goes away; the data stays on its PVC (`whenScaled: Retain`).

```bash
kubectl -n expense scale statefulset/mysql --replicas=0
```

| Expect | Where | About |
| --- | --- | --- |
| `StatefulSetScaledToZero` (warning) | #expense-alerts | 1-2 min |
| `MySQLDown` (critical): no `mysql_up` series any more | #expense-alerts + e-mail | 1-2 min |
| `ProbeFailed` (critical) for `mysql_tcp`, `backend_svc`, `app_ready` | #expense-alerts + e-mail | 1-2 min (expected, confirm live) |
| `PodNotReady` for both backend pods (readiness checks the DB) | #expense-alerts | 1-2 min (expected, confirm live) |
| `DeploymentReplicasMismatch` for backend (0 of 2 available) | #expense-alerts | 1-2 min (expected, confirm live) |

The backend pods are **not** restarted: their liveness probe does not call the database.

Watch:

- Grafana → Platform → Pod health → "StatefulSets desired vs ready" and "Not-ready pods".
- `kubectl -n expense get pods` (mysql-0 gone, backend 0/1 Ready).
- `kubectl -n expense get pvc data-mysql-0` (still Bound: the data is safe).

Restore (either):

```bash
kubectl -n expense scale statefulset/mysql --replicas=1
# or: terraform plan (shows replicas 0 -> 1), terraform apply
```

mysql-0 starts on the same volume (no re-initialisation), the backend becomes Ready, every alert resolves.
