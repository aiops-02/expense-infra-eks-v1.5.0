# Drill 07: scale the backend to 0

Someone "temporarily" scales the API down and forgets it. kps's `KubeDeploymentReplicasMismatch`
stays silent (spec 0 = available 0); our rules notice.

```bash
kubectl -n expense scale deploy/backend --replicas=0
```

| Expect | Where | About |
| --- | --- | --- |
| `DeploymentScaledToZero` (warning) | #expense-alerts | 1-2 min |
| `BackendDown` (critical): no backend target to scrape | #expense-alerts + e-mail to `alert_email_expense` | 1-2 min (expected, confirm live) |
| `ProbeFailed` (critical) for probes `app_ready` and `backend_svc` | #expense-alerts + e-mail | 1-2 min (expected, confirm live) |

Watch:

- Grafana → Platform → Pod health → "Deployments desired vs available" (backend 0 / 0).
- `kubectl -n expense describe deploy backend` (Replicas: 0 desired).
- The app: `https://expense.<your domain>` loads, but every API call fails (502 from nginx).

Restore (either):

```bash
kubectl -n expense scale deploy/backend --replicas=2
# or let Terraform put back what the code says (laptop, terraform/):
terraform plan    # shows the drift: kubectl_manifest.backend[...] replicas 0 -> 2
terraform apply
```

Every alert resolves within ~2 minutes ([RESOLVED] messages, e-mail for the critical ones).
