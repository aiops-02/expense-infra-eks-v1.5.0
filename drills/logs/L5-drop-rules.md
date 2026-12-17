# Drill L5: drop noise at the source, or in the pipeline

Health checks are the noisiest lines a web app can write: every few seconds, per pod, forever, and
nobody ever reads them. Two places can remove them:

| Where | How | Cost | Visible where |
| --- | --- | --- | --- |
| **At the source** (the app's own config, owned by the app team) | nginx `access_log ... if=$loggable` (`k8s/expense/app/frontend.yaml`) | nothing is written at all | the line is in **neither** `kubectl logs` nor Loki |
| **In the pipeline** (Alloy, owned by the platform team) | `stage.drop` with `drop_counter_reason = "health_checks"` (`k8s/platform/alloy/config.alloy`) | written to disk, read, then thrown away | in `kubectl logs`, **not** in Loki, **counted** by reason |

## 1. At the source: the frontend

The kubelet probes `/` every 10 s per pod (`kube-probe/1.37`), the ALB every 15 s per target
(`ELB-HealthChecker/2.0`). Neither appears:

```bash
kubectl -n expense logs deploy/frontend -c frontend --since=2m | grep -cE 'kube-probe|ELB-HealthChecker'
# 0
kubectl -n expense logs deploy/frontend -c frontend --since=2m | tail -3     # real requests only (and blackbox probes)
```

(The blackbox exporter's checks, user agent `Blackbox Exporter/...`, ARE logged on purpose: they are
synthetic users and go through the whole path.)

## 2. In the pipeline: a pod that does log its probes

Our backend logs every request but drops its probes **at the source** (image eks-1.1.0: pino-http
skips `/api/health/*`; `/metrics` is a separate server and never logged), so nothing of ours reaches
this stage. This drill brings a pod that writes a probe-like line and a real line every second:

```bash
kubectl -n expense run drill-l5-probe-noise --image=busybox:1.36 --restart=Never \
  --labels=drill=true,app.kubernetes.io/name=drill-l5-probe-noise -- \
  sh -c 'i=0; while true; do i=$((i+1)); echo "10.20.1.9 - - \"GET /api/health/ready HTTP/1.1\" 200 2 \"-\" \"kube-probe/1.37\""; echo "real work item $i"; sleep 1; done'
```

| Expect | Where |
| --- | --- |
| both kinds of lines | `kubectl -n expense logs drill-l5-probe-noise --tail=4` |
| only `real work item N` | Explore: `{namespace="expense", pod="drill-l5-probe-noise"}` |
| about 1 line/s with reason `health_checks` on the pod's node | Grafana → Platform → Logging pipeline → Alloy → "Lines dropped/s by reason" |

Undo:

```bash
kubectl -n expense delete pod drill-l5-probe-noise
```

Question for the class: who should own the drop of the frontend's probes? (The app team: it is their
log format, and the cheapest drop is the line never written. The platform's `stage.drop` is a safety
net for apps that can't be changed.)
