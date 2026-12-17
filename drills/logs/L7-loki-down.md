# Drill L7: Loki down, nothing lost

What happens to the logs while Loki is down? Alloy remembers its read position per file and retries
the push with back-off (0.5 s ... 5 min, 10 tries: about 8 minutes in total). A short outage is a
delay, not a gap.

Note the time, then stop Loki (the StatefulSet belongs to the Helm release; its volume stays):

```bash
date -u +%H:%M:%S
kubectl -n monitoring scale statefulset/loki --replicas=0
```

Make some log lines while it is down (any traffic will do):

```bash
source /etc/profile.d/expense.sh
for i in $(seq 1 30); do curl -s -o /dev/null "https://expense.$DOMAIN/?drill=l7-$i"; sleep 2; done
```

Wait 3 minutes in total, then start it again:

```bash
kubectl -n monitoring scale statefulset/loki --replicas=1
kubectl -n monitoring rollout status statefulset/loki
```

| Expect | Where | ≈ |
| --- | --- | --- |
| `LokiDown` (critical, + e-mail) | #platform-alerts | 1–2 min after the scale-down (expected, confirm live) |
| Alloy retries (connection errors, no 2xx) on every node | Platform → Logging pipeline → Alloy → "Send failures" | during the outage |
| `LokiDown` resolves | #platform-alerts | 1–2 min after the restart |
| The `?drill=l7-N` requests appear, at their original times: no gap | Explore `{namespace="expense", container="frontend"} \|= "drill=l7"` | a minute after the restart |

While Loki is down its ruler is down too: no log alert can fire. The Prometheus alert `LokiDown`
covers that blind spot (the platform watches its own pipeline).

On the way down Loki flushes the chunks it holds to S3 (`flush_on_shutdown`); see the new objects:

```bash
# bucket = terraform output loki_bucket = expense-loki-<account>-<region>
aws s3 ls "s3://expense-loki-$(aws sts get-caller-identity --query Account --output text)-$AWS_REGION/" --recursive | tail -5
```

A longer outage (more than ~8 minutes) is a gap: Alloy gives up on old batches
(`AlloyCannotSendLogs`, reason `ingester_error`).
