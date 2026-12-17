# Drill L2: the log files on the node (what Alloy reads)

A container writes to stdout/stderr. The container runtime and the kubelet put each line into a file
on the node; Alloy (one pod per node) reads those files. Look at them yourself.

Pick the node of a frontend pod and open a debug shell on it (the node's filesystem is under `/host`):

```bash
NODE=$(kubectl -n expense get pod -l app.kubernetes.io/name=frontend -o jsonpath='{.items[0].spec.nodeName}')
kubectl debug node/$NODE -it --image=busybox:1.36
```

Inside the debug shell:

```sh
ls /host/var/log/pods/ | grep '^expense_'
# expense_frontend-7c9..._<pod UID>   one folder per pod: <namespace>_<pod>_<UID>
ls /host/var/log/pods/expense_frontend-*/
# frontend  nginx-exporter            one folder per container
ls -l /host/var/log/pods/expense_frontend-*/frontend/
# 0.log                               one file per container START (0 = first start)
tail -3 /host/var/log/pods/expense_frontend-*/frontend/0.log
# 2026-12-10T12:00:01.123456789Z stdout F {"time":"...","status":200,...}
#   <time>                         <stream> <F = full line, P = partial> <the line>
exit
```

| See | Why it matters |
| --- | --- |
| The pod **UID** in the folder name | Alloy builds the path from it (`/var/log/pods/*<uid>/<container>/*.log`) but never makes it a label |
| One folder per container: `frontend` and `nginx-exporter` | each container is its own Loki stream (`container` label) |
| The CRI prefix `<time> stdout F` | `stage.cri` in config.alloy removes it and keeps the kubelet's timestamp |

Now a restart: run drill 01 and list its files after a few crashes.

```bash
kubectl apply -f drills/01-crashloop.yaml
sleep 90
NODE=$(kubectl -n expense get pod -l app.kubernetes.io/name=drill-01-crashloop -o jsonpath='{.items[0].spec.nodeName}')
kubectl debug node/$NODE -it --image=busybox:1.36 -- sh -c 'ls -l /host/var/log/pods/expense_drill-01-crashloop-*/app/'
```

Expect `0.log`, `1.log`, `2.log` ...: a new file per restart. The kubelet keeps only the newest
couple of files of a container (older ones are deleted); Alloy has already read them, so Loki keeps
the output of every start (`{namespace="expense", container="app"} |= "FATAL"` in Explore).

Undo:

```bash
kubectl delete -f drills/01-crashloop.yaml
# kubectl debug leaves its pods (node-debugger-<node>-<id>) in namespace default:
kubectl -n default get pods -o name | grep node-debugger | xargs -r kubectl -n default delete
```
