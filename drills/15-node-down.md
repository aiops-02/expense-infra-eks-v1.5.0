# Drill 15: a worker node dies

The node group has 2 nodes (On-Demand by default; with `node_capacity_type = "SPOT"` this is what a Spot reclaim looks like). Terminate
the one **not** running `mysql-0`, so the database keeps its EBS volume where it is.

```bash
# 1. which node runs mysql-0?
kubectl get pod -n expense mysql-0 -o wide           # column NODE
kubectl get nodes
# 2. the OTHER node's EC2 instance id (providerID = aws:///<az>/<instance-id>)
NODE=<the other node name>
ID=$(kubectl get node "$NODE" -o jsonpath='{.spec.providerID}' | awk -F/ '{print $NF}')
echo "$NODE -> $ID"
# 3. kill it (the workstation role may do this; the node group replaces it)
aws ec2 terminate-instances --instance-ids "$ID"
```

| Expect | Where | About |
| --- | --- | --- |
| `NodeNotReady` (critical), title `[INCIDENT] [FIRING] NodeNotReady` | #platform-alerts + e-mail to `alert_email_platform` | 1-2 min |
| Pod alerts of pods on that node (`PodNotReady`, ...): **inhibited** by `NodeNotReady` (same `node`) | nowhere | |
| `BackendDown`, `ProbeFailed`, SLO alerts **only if** the app is really hurt (normally not: 2 replicas of backend and frontend, PDBs) | #expense-alerts | |

The node disappears from `kubectl get nodes` after a few minutes; the node group starts a
replacement, which is Ready after 3-5 minutes. `NodeNotReady` resolves when the old node object
is gone. Pods from the dead node are rescheduled on the surviving node and the new one.

Watch:

- Grafana → Platform → Pod health → "Nodes not ready" and "Firing alerts" (the `node` column).
- `kubectl get nodes -w`
- `kubectl get pods -A -o wide --field-selector spec.nodeName=$NODE`
- Alertmanager UI → the inhibited alerts are listed with "Inhibited" (filter: show inhibited).

Restore: nothing to do; the node group replaces the node. Check `kubectl get nodes` shows 2 Ready.
