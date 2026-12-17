# T2: Follow one request through every hop

**Owner:** -

## Do

1. Browser DevTools -> Network -> an `/api/expenses` request -> Response headers: `X-Request-ID`,
   `X-Amzn-Trace-Id`, `Server-Timing` (dbwait, db, app).
2. Grafana -> **Expense / Request journey** -> paste the request_id -> "Every log line of the request".
3. Click its `trace_id` -> the trace; in Tempo a span -> "Logs for this span". (Only `/api/` lines have a
   trace_id: static files and `/api/health/` are not traced, so their lines have none and no link.)
4. After ~5 minutes: `scripts/alb-request.sh <X-Amzn-Trace-Id>` on the workstation (later than 15 minutes:
   add `--minutes 60` or `--at "<the request's time>"`).

## Watch

| Hop | Number | Source |
| --- | --- | --- |
| ALB itself | request + response processing time | alb-request.sh |
| ALB -> nginx | target_processing_time - request_time | alb-request.sh, nginx line |
| nginx | request_time - upstream_response_time | nginx line |
| nginx -> backend | upstream_response_time - responseTime | both lines / span difference |
| backend | responseTime - db_wait_ms - db_ms | backend line, Server-Timing |

## Explain

The numbers add up per request (within a few ms; small negatives are rounding). Subtract durations of ONE request, never start times across pods.

## Undo

-
