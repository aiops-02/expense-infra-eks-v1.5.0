# Drill L9: follow one request (request_id)

One click in the browser is one line in the frontend's log and one line in the backend's log. They
share an id: nginx gives every request a `$request_id` (32 hex characters), writes it into its JSON
access line and sends it to the backend as the `X-Request-ID` header; the backend (eks-1.1.0) uses it
as its own `request_id` and returns it in the `X-Request-ID` response header. No tracing needed to
join the two lines.

## 1. Make a request and get its id

From the workstation, one request through the ALB, printing the response header:

```bash
source /etc/profile.d/expense.sh     # DOMAIN
curl -s -o /dev/null -D - -X POST "https://expense.$DOMAIN/api/auth/signin" \
  -H 'content-type: application/json' -d '{"email":"drill@example.com","password":"not-the-password"}' \
  | grep -i '^x-request-id'
# x-request-id: 5f0c2a9e8d7b4c61a3e2f1d0c9b8a7e6
```

Or take one from the logs (any frontend line that went to the backend):

```logql
{namespace="expense", container="frontend"} | json | __error__="" | uri =~ "/api/.*"
  | line_format "{{.request_id}} {{.status}} {{.method}} {{.uri}}"
```

## 2. Find both lines

Grafana → Explore → Loki (or Expense / Logs → "Follow one request": paste the id into the
`request_id` box at the top):

```logql
{namespace="expense"} |= "5f0c2a9e8d7b4c61a3e2f1d0c9b8a7e6"
```

| Expect | Why |
| --- | --- |
| exactly two lines: `container="frontend"` and `container="backend"` | one request, one line per hop |
| frontend: `status`, `request_time` (seconds), `upstream_response_time` | nginx's view: what the user got, how long it took in total |
| backend: `route`, `res.statusCode`, `responseTime` (milliseconds), `level` | the backend's view: which route, how long the backend itself took |
| `request_time` ≥ `responseTime` / 1000 | the difference is nginx + network |

`|= "<id>"` is a plain text search on purpose: the id is unique, so text search can't match a wrong
line here (compare drill L8), and it works across both formats without `| json`.

## 3. The same with a failure

Run drill L6 (MySQL down, sign-in loop), take a `request_id` from
`{namespace="expense", container="backend"} | json | err_code != ""` and search it: the backend line
has `err_code` (`ENOTFOUND`) and level `error`, the frontend line `"status":500` for the same request.
One search answers "what did the user get, and why".

## 4. Where it stops

- Health checks have no lines on either side (dropped at the source), so they can't be followed.
- Requests for static files (`/`, `/assets/...`) never reach the backend: one frontend line only.
- Inside the backend there is one line per request, not one per database query: for the time spent
  in each step you need traces (next version).

Undo: nothing to undo.
