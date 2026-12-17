# T1: The first trace

**Owner:** -

## Do

Add one expense in the browser (`https://expense.<domain>`). Then Grafana -> Explore -> **Tempo** ->
Search: Service Name `expense-frontend` (or TraceQL `{ resource.service.name = "expense-frontend" }`),
open the newest trace. Its root (nginx) span is named `/api/` for every API call: to find the add, search
TraceQL `{ resource.service.name = "expense-backend" && name = "POST /api/expenses" }`.

## Watch

| Look at | Expected |
| --- | --- |
| spans | nginx SERVER `/api/` (named after the nginx `location`, the same for every API call; seen live) -> backend SERVER `POST /api/expenses` -> `request handler - /api/expenses` -> mysql2 CLIENT spans (one per query) |
| span kinds and timing | SERVER / CLIENT / INTERNAL. Within one service, children sit inside their parent's bar. The backend spans can end up to about 1 ms after the nginx span, on the same node too; now and then more (see Explain). Check `k8s.node.name` before blaming the clocks |
| attributes | `http.route`, `http.response.status_code`, `db.query.text` (with the `/*traceparent=...*/` comment) |
| resource | `service.name`, and from Alloy `k8s.namespace.name`, `k8s.pod.name`, `k8s.node.name` |

## Explain

A trace = one request; spans = its steps; the trace id travels in the `traceparent` header (nginx -> backend) and in the SQL comment (backend -> MySQL slow log).

Parent and child come from the ids (`parentSpanId`), not from the timestamps. Each process stamps its own
spans, so bars from two services need not nest exactly:

- nginx's spans have whole-millisecond times; the backend's start times are whole milliseconds too
  (the Node SDK takes the start from the wall clock in ms and adds a precise duration), so its bars can
  sit up to 1 ms off;
- the backend ends its SERVER span when Node reports the response as sent, and the `request handler`
  span after that. nginx can already have read the response and closed its own span by then, more so
  when the backend's event loop is busy;
- across nodes, each host's clock adds its own small offset on top.

### Notes (measured 2026-12-16)

100 `POST /api/expenses` traces from the k6 journey, nodes `ip-10-20-7-230` and `ip-10-20-17-242`, two
frontend and two backend pods spread over both:

| nginx and backend | traces | a backend span ends after the nginx span | by (mean / max) |
| --- | --- | --- | --- |
| same node | 82 | 78 | 0.92 ms / 13.3 ms |
| different nodes | 18 | 16 | 0.62 ms / 4.5 ms |

The overshoot is the same on one node as across two, so it is not clock skew: it is how the two
services stamp their spans (above). Nothing in our OpenTelemetry setup to fix.

## Undo

-
