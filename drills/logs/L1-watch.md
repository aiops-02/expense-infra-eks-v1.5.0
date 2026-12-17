# Drill L1: list + watch (how Alloy learns which pods exist)

Alloy never asks Kubernetes "what's new?" in a loop. It **lists** the pods once, then keeps one HTTP
request open (**watch**): the API server pushes an event only when a pod is added, changed or deleted.
This drill opens the same kind of watch by hand.

Workstation, terminal 1 (a local proxy to the API server, with your credentials):

```bash
kubectl proxy --port=8001
```

Terminal 2: watch the backend pods. `-N` = print as the bytes arrive (the answer is a chunked HTTP
response that never ends):

```bash
curl -sN 'http://127.0.0.1:8001/api/v1/namespaces/expense/pods?watch=1&labelSelector=app.kubernetes.io/name=backend' |
  jq -c '{type, pod: .object.metadata.name, phase: .object.status.phase, ready: ([.object.status.conditions[]? | select(.type == "Ready") | .status][0]), rv: .object.metadata.resourceVersion}'
```

First you get one `ADDED` per existing pod (that is the "list" part), then **nothing**. Leave it.

Terminal 3: replace one backend pod.

```bash
kubectl -n expense delete pod "$(kubectl -n expense get pod -l app.kubernetes.io/name=backend -o name | head -1 | cut -d/ -f2)"
```

| Expect in terminal 2 | When |
| --- | --- |
| `MODIFIED` for the old pod (deletionTimestamp set, ready False), several more as it shuts down, then `DELETED` | immediately |
| `ADDED` for the new pod (Pending), `MODIFIED` as it gets a node, an IP, starts, becomes ready | within seconds |
| silence again | as long as nothing changes |

Each event carries the whole pod object and a new `resourceVersion` (`rv`): a reconnecting client
says "continue after rv X" and misses nothing.

Alloy does the same with one difference: `field = "spec.nodeName=<its node>"`
(`k8s/platform/alloy/config.alloy`, step 1). Try that filter yourself:

```bash
NODE=$(kubectl -n expense get pod -l app.kubernetes.io/name=backend -o jsonpath='{.items[0].spec.nodeName}')
curl -sN "http://127.0.0.1:8001/api/v1/pods?watch=1&fieldSelector=spec.nodeName=$NODE" | jq -c '{type, ns: .object.metadata.namespace, pod: .object.metadata.name}'
```

Every pod of that node, all namespaces, and nothing from the other nodes.

Look: Grafana → Platform → **Logging pipeline** → Kubernetes watch → "Alloy discovery updates/s": flat,
with a short bump on the node(s) where the pod was deleted and created.

Undo: Ctrl-C in terminals 1 and 2. The deleted pod was already replaced by its Deployment.
