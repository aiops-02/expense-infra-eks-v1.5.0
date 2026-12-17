# T6: Network delay nginx -> backend

**Owner:** platform

## Do

```bash
FE=$(kubectl -n expense get pods -l app.kubernetes.io/name=frontend -o jsonpath='{.items[0].metadata.name}')
BE_IP=$(kubectl -n expense get svc backend -o jsonpath='{.spec.clusterIP}')
drills/traces/netem.sh expense "$FE" 40 "$BE_IP"
```
Note: kube-proxy translates the Service IP after the packet leaves the pod, so filtering on the
ClusterIP works inside the pod. Verify; if not, use a backend pod IP.

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| nginx span - backend span ~40 ms+ | Tempo | |
| `upstream_connect_time` grows (no keepalive: every request connects) | nginx line | |
| backend time flat | backend histogram | |

## Explain

Only one of the two frontend pods is affected: compare traces by `k8s.pod.name`.

## Undo

`drills/traces/netem.sh --clear expense "$FE"`
