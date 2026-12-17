# Drill L8: why structured logs (plain text vs JSON vs "parse what you can't change")

Three formats, the same question: **which requests failed?**
All queries: Grafana → Explore → Loki, last 15 minutes.

## 1. Plain-text search on a JSON line: wrong answers

Make one real 502 and one decoy (a 200 whose user agent contains " 502 "):

```bash
source /etc/profile.d/expense.sh
kubectl -n expense scale deploy/backend --replicas=0           # /api/ -> 502 from nginx
sleep 20; curl -s -o /dev/null -w '%{http_code}\n' "https://expense.$DOMAIN/api/categories"
kubectl -n expense scale deploy/backend --replicas=2
curl -s -o /dev/null -w '%{http_code}\n' -A 'monitor 502 check' "https://expense.$DOMAIN/"
```

| Query | Finds | Why |
| --- | --- | --- |
| `{namespace="expense", container="frontend"} \|= " 502 "` | only the **decoy** (a 200) | in JSON the status is `"status":502,`: no spaces around it |
| `{namespace="expense", container="frontend"} \|= "502"` | the 502, the decoy, and 200s whose `request_id` (32 hex characters), byte count or time happens to contain `502` | text search doesn't know which field it matched |
| `{namespace="expense", container="frontend"} \| json \| status >= 500` | exactly the real 5xx | `status` is a JSON **number**, compared as a number |

The same parser gives every other field for free:
`... | json | request_time > 0.5`, `... | json | uri =~ "/api/.*" | line_format "{{.status}} {{.uri}}"`.

## 2. One stream, two formats

nginx writes its access log as JSON (stdout) but its **error log** as plain text (stderr); both land
in the same container log file, so the same stream:

```logql
{namespace="expense", container="frontend"} | json | __error__ != ""
```

Only the lines `| json` could **not** parse: the nginx error lines from step 1
(`connect() failed (111: Connection refused) while connecting to upstream`). That is why every
frontend rule and panel has `| json | __error__=""`: keep the JSON lines, skip the others.
`stream` (stdout/stderr) is structured metadata here: `{...} | stream="stderr"` shows the same lines.

## 3. A format you can't change: MySQL

MySQL writes its own fixed text format. Parse it at query time with `pattern`:

```logql
{namespace="expense", container="mysql"}
  | pattern "<ts> <thread> [<prio>] [<code>] [<subsystem>] <msg>"
  | prio != "Note"
```

Every line becomes fields (`prio` = System / Warning / ERROR, `code` = MY-xxxxxx, `msg`). Lines that
don't fit the pattern (the image's entrypoint output) keep empty fields.

The exporter sidecar next to it logs `key=value` pairs (logfmt):

```logql
{namespace="expense", container="mysqld-exporter"} | logfmt | level != "INFO"
```

| Format | Who decides | Query |
| --- | --- | --- |
| JSON (frontend access log) | the app team (a config change) | `\| json` |
| logfmt (mysqld-exporter) | the tool | `\| logfmt` |
| JSON (backend, since eks-1.1.0) | the app team (a code change: pino) | `\| json \| res_statusCode >= 500`, `\| level="error"` |
| fixed text (MySQL, nginx error log) | nobody we can ask | `\|=`, `\|~`, `\| pattern`, `\| regexp` |

Undo: nothing (step 1 already scaled the backend back to 2).
