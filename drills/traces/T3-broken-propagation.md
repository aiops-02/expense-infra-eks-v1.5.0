# T3: Broken context propagation

**Owner:** expense (their nginx config)

## Do

```bash
kubectl -n expense edit configmap frontend-nginx
#   in location /api/: replace   otel_trace_context propagate;
#                       with      proxy_set_header traceparent "";
kubectl -n expense rollout restart deploy/frontend
```
Use the app for a minute.

## Watch

| Look at | Expected |
| --- | --- |
| Tempo search `expense-frontend` | traces with ONE span (nginx alone) |
| Tempo search `expense-backend` | the backend as its own root trace |
| nginx and backend log lines of one request | different `trace_id` |
| service graph | the edge nginx -> backend disappears |

## Explain

Without the header the backend starts a new trace: two halves nobody can join. Every hop must pass the context on.

## Undo

`terraform apply` (laptop) restores the ConfigMap (drift), then `kubectl -n expense rollout restart deploy/frontend`.
