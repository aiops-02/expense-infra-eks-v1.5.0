# T8: Tempo down: spans are memory-only

**Owner:** platform

## Do

```bash
date -u +%H:%M:%S
kubectl -n monitoring scale statefulset/tempo --replicas=0
# use the app for 5+ minutes
kubectl -n monitoring scale statefulset/tempo --replicas=1
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| `TempoDown` | #platform-alerts | ~1-2 min (expected, confirm live) |
| `AlloyCannotSendSpans` (queue > 0, then dropped spans) | #platform-alerts, Platform / Tracing pipeline | ~2-3 min (expected, confirm live) |
| traces of the outage window after the restart | Tempo search | **missing**, except the last few minutes Alloy still held |

## Explain

Seen locally with the same versions: Alloy retries a batch for about 5 minutes, then drops it (`otelcol_exporter_send_failed_spans_total`, error_type Unavailable); batches that were still retrying when Tempo came back were delivered. Contrast with L7: log lines are re-read from the files on the node, spans have no file.

## Undo

Scale back to 1 (above).
