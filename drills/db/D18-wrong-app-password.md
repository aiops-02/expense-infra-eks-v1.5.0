# D18: Wrong DB password in the app

**Owner:** expense (their config change)

## Break

```bash
kubectl -n expense patch secret mysql-credentials -p '{"stringData":{"DB_PASSWORD":"wrong-on-purpose"}}'
kubectl -n expense rollout restart deploy/backend
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| new backend pods never get ready (readiness checks the DB) | Platform / Pod health -> Not-ready pods | the old pods keep serving during the rolling update: verify what users see |
| `ER_ACCESS_DENIED_ERROR` | backend log | |
| `Access denied for user 'expense'` | MySQL error log | |
| alerts | `PodNotReady` / `DeploymentReplicasMismatch`, `MySQLAuthFailures` | #expense-alerts |

## Explain

A config change becomes an outage. Watch how the rollout protects you (maxUnavailable) and verify live what users see.

## Undo

`terraform apply` (laptop): puts the Secret back (drift), then `kubectl -n expense rollout restart deploy/backend`.
