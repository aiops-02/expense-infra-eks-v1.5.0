# Drill L3: logs outlive pods

`kubectl logs` reads the files on the node (drill L2). When a pod is **replaced** (deleted, evicted,
rescheduled), its files go with it. When a container only **restarts**, the pod (and the previous
file) stays: `kubectl logs --previous` still works. Loki keeps both cases.

Note the name and UID of one backend pod:

```bash
OLD=$(kubectl -n expense get pod -l app.kubernetes.io/name=backend -o jsonpath='{.items[0].metadata.name}')
kubectl -n expense get pod "$OLD" -o jsonpath='{.metadata.uid}{"\n"}'
kubectl -n expense logs "$OLD" | jq -c '{level, msg}'
# {"level":"info","msg":"expense-backend listening on port 8080"}
# {"level":"info","msg":"metrics listening on :9101"}
```

Replace it, then ask Kubernetes for its logs:

```bash
kubectl -n expense delete pod "$OLD"
kubectl -n expense logs "$OLD"
# Error from server (NotFound): pods "<old>" not found
```

Grafana → Explore → **Loki**:

```logql
{namespace="expense", pod="<old pod name>"}
```

| Expect | Why |
| --- | --- |
| The old pod's start lines **and** its last ones, msg `SIGTERM received, shutting down ...` and `shutdown complete` (`... \| json \| line_format "{{.msg}}"` shows only the messages) | the backend logs its graceful shutdown; Alloy read those lines before the files were removed |
| No UID anywhere in the labels | `pod` is the label; the UID was only in the file path |
| `{namespace="expense", container="backend"}` shows the old and the new pod | same container name, different `pod` label = different streams |

Restart vs replacement: drill 01 restarts its container in the **same** pod (same name, new
`<n>.log` file): `kubectl logs --previous` shows the last crash; Loki shows every crash.

Undo: nothing. The Deployment already replaced the pod.
