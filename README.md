# Expense on EKS: metrics, alert ownership, logs, traces and an AIOps agent (v1.5.0)

The Expense app on EKS with **one `terraform apply`**: cluster, ALB, workstation, the app with its exporter
sidecars, kube-prometheus-stack + blackbox, pod-health alerts for every namespace, **alert ownership**
(platform team vs expense team, two Slack channels), failure drills, and **logs**:

- the frontend writes **JSON access logs** (a config change, the image is unchanged),
- **Grafana Alloy** (one pod per node) collects every container's log,
- **Loki** (one pod, S3, 7 days, tenantless) stores them, Grafana searches them,
- Loki's ruler sends **log alerts** to the same Alertmanager, with the same ownership routing.

and, new in v1.4.0, **traces** and **where the time of one request goes**:

- the frontend's nginx **starts a trace** for every `/api/` request (image `eks-1.1.0`, `ngx_otel_module`), the backend
  **continues it** with one child span per MySQL query and one per password hash (image `eks-1.2.1`, OpenTelemetry Node SDK),
- **Alloy** (the same DaemonSet) receives the spans over OTLP and sends them to **Tempo** (one pod, S3, 72 h),
- Tempo's **metrics-generator** turns the spans into metrics (service graph, span metrics) in Prometheus,
- **exemplars**: a dot on a latency panel opens the trace of that request; log line ↔ trace links both ways,
- the **latency breakdown** of one request, hop by hop: internet, ALB (access logs in S3 + CloudWatch), nginx,
  backend, the DB pool, the network to MySQL, MySQL itself (performance_schema),
- **database observability**: MySQL slow query log and error log in Loki, connection/lock/buffer-pool metrics,
  the backend's pool metrics, DB alerts with inhibition, 10 trace drills and 19 database drills.

and, new in v1.5.0, an **AIOps incident agent** (namespace `monitoring`, **read-only**):

- Alertmanager sends every alert to the agent's in-cluster webhook. The agent waits **2 minutes** so related alerts form
  **one incident**, then posts `🔴 [INC-…] OPENED — investigating` to the existing Slack alert channel,
- it investigates with **Claude Sonnet 5.5 on Amazon Bedrock** using metrics, logs, traces, Kubernetes objects and
  events, Grafana dashboards, CloudWatch ALB metrics, the GitHub repos and **past incidents**,
- it posts an **RCA** summary to Slack and writes the full Markdown RCA (you copy it with `scripts/get-incidents.sh`
  and commit it to the incidents repo
  `aiops-02/expense-incidents` yourself); then it watches for **1 hour** and investigates new alerts as follow-ups,
- least privilege: Kubernetes get/list/watch only (no Secrets, no exec), Grafana Viewer, CloudWatch/ELB read, Bedrock
  inference on one model, EKS Pod Identity (no keys). Usage, setup and maintenance:
  **[docs/aiops-agent.md](docs/aiops-agent.md)**.

**Repo:** `expense-infra-eks-v1.5.0`, `git clone https://github.com/aiops-02/expense-infra-eks-v1.5.0.git`
(set the same URL as `repo_url` in `terraform.tfvars` and the `drills` output prints it).
Below, `$REPO_URL` stands for that URL.

## What you edit: only `terraform/terraform.tfvars`

Domain, Slack webhooks, Gmail app password and alert e-mails all come from `terraform.tfvars` (git-ignored).
Files that need them are templates (`*.tftpl`, filled by `templatefile()`). There is nothing to edit in `k8s/`.
The logs and traces need **no** new required variable.

| Variable | What |
| --- | --- |
| `aws_region`, `domain_name`, `admin_principal_arn` | region, an existing Route 53 public zone, the IAM user/role you run Terraform as (`terraform.tfvars.example`) |
| `admin_cidrs` *(optional)* | left out: your public IP `/32`, detected on every plan (`data.http.my_ip`). After an IP change, `terraform apply` updates the ALB rules, EKS API allow-list and SSH rule |
| `workstation_ami_name`, `workstation_ami_owner` *(optional)* | default: the JoinDevOps `Redhat-9-DevOps-Practice*` AMI of `973714476881`, found by `data.aws_ami.workstation` |
| `slack_webhook_expense` *(sensitive)* | incoming webhook of **#expense-alerts** |
| `slack_webhook_platform` *(sensitive)* | incoming webhook of **#platform-alerts** (may be the same URL if you have one channel: the `[expense]` / `[platform]` title prefix still shows the route) |
| `smtp_password` *(sensitive)* | Gmail **app password** of `alert_email_from` (Google account → Security → 2-Step Verification → App passwords) |
| `alert_email_from` | that Gmail account: sender of every alert e-mail and the SMTP login |
| `alert_email_expense` | gets critical expense alerts |
| `alert_email_platform` | gets critical platform alerts and `[INCIDENT]` e-mails |
| `loki_retention_hours`, `repo_url` *(optional)* | log retention (168 = 7 days), the clone URL printed by `terraform output drills` |
| `enable_alb_access_logs`, `alb_logs_retention_days` *(optional)* | the ALB's own access logs into S3, **on** by default (§ Where the time goes), kept 7 days |
| `tempo_chart_version`, `tempo_retention_hours` *(optional)* | Tempo chart 3.2.2, traces kept 72 h |
| `slack_webhook_aiops` *(sensitive, v1.5.0)* | incoming webhook the AIOps agent posts incidents to (the existing alert channel's URL is fine) |
| `github_incidents_token` *(optional, sensitive, v1.5.0)* | empty (default): RCAs are committed by hand. Set: the agent commits them itself ([docs/aiops-agent.md §5.8](docs/aiops-agent.md)) |
| `github_read_token` *(optional, sensitive)*, `aiops_agent_image`, `bedrock_model_id`, `aiops_*` *(optional)* | AIOps agent: read token (repos are public, so optional), image, model, timers, budget ([docs/aiops-agent.md §5.1](docs/aiops-agent.md)) |

The other passwords (MySQL, JWT, exporter, Grafana `admin / ExpenseLab@123`) are **fixed lab values committed
in Git** (`k8s/expense/app/secrets.yaml`, `k8s/platform/grafana-admin.yaml`). Loki reaches S3 through **EKS Pod
Identity**, and so do Tempo (S3) and Grafana (CloudWatch, read only): there are no access keys anywhere.

## Install

One stack per account and region: the names (cluster `expense-eks`, ALB, target groups, DNS records, buckets)
are fixed. Destroy any other copy of this course stack first.

```bash
# laptop (Git Bash), AWS CLI logged in as admin_principal_arn
git clone "$REPO_URL" && cd "$(basename "$REPO_URL" .git)/terraform"
cp terraform.tfvars.example terraform.tfvars      # fill in every value
terraform init
terraform apply                                   # from zero, no manual step (EKS alone takes ~15 min)
terraform plan                                    # must say: No changes
terraform output                                  # urls, grafana_login, workstation_ssh, drills, loki_bucket, tempo_bucket, alb_logs_bucket
```

What the apply builds, in order (`terraform/k8s-platform.tf`, `terraform/logging.tf`, `terraform/tracing.tf`,
`terraform/cloudwatch.tf`, `terraform/k8s-expense.tf`):

| Step | What | Owner |
| --- | --- | --- |
| 0 | VPC, EKS, ALB + 5 target groups (one of them `expense-frontend-api`: `/api/*` of the app host), ACM, Route 53, LB controller, EBS CSI + `gp3`, metrics-server, workstation; S3 buckets `expense-loki-…`, `expense-tempo-…`, `expense-alb-logs-<account>-<region>` (ALB access logs, 7 days); IAM roles + Pod Identity for Loki, Tempo and Grafana (CloudWatch read only) | platform |
| 1 | Namespaces `monitoring` (`team: platform`), `expense` (`team: expense`); label `team: platform` on `kube-system` | platform |
| 2 | Secrets: `alertmanager-secrets` (monitoring), `alerting-secrets` (expense) from tfvars; `grafana-admin`; app Secrets | both |
| 3 | `helm_release.kps`: kube-prometheus-stack 94.5.0 (values from `kps-values.yaml.tftpl`: Loki, Tempo and CloudWatch datasources, exemplar storage, remote-write receiver) | platform |
| 4 | `helm_release.blackbox` 12.1.0; `helm_release.loki` (community chart 22.0.0, Loki 3.7.11); `helm_release.alloy` (chart 1.16.1, Alloy v1.22.1, + OTLP 4317/4318); `helm_release.tempo` (community chart 3.2.2, Tempo 3.1.2) | platform |
| 5 | MySQL (+ `slow-log` sidecar, `mysql-config`) → backend `eks-1.2.1` → frontend `eks-1.1.0` (JSON access log, tracing) → PDBs → frontend TargetGroupBindings `frontend` and `frontend-api` (each waits for its rollout) | expense |
| 6 | Pod-health, logging-pipeline, tracing-pipeline and latency-ownership rules, Loki/Alloy/Tempo ServiceMonitors, Grafana/Prometheus/Alertmanager TGBs; expense ServiceMonitors, ScrapeConfigs, rules, latency rules, **LogQL rules**, AlertmanagerConfig (with inhibit rules) | both |
| 7 | Dashboards: folder **Platform** (Pod health, Nodes, Logging pipeline, Tracing pipeline), folder **Expense App** (3 + Expense / Logs, Expense / Request journey, Expense / MySQL) | both |

Check after the apply:

- `https://expense.<domain>` answers 200 (the ALB gives 503 for about a minute until pod IPs are healthy).
- `https://grafana.<domain>` (`admin / ExpenseLab@123`; Grafana keeps logins across restarts, its database is on a
  1Gi gp3 PVC), `https://prometheus.<domain>`, `https://alertmanager.<domain>`
  open from an `admin_cidrs` IP. Prometheus → Status → Targets: backend 2, frontend 2, mysql 1, blackbox, loki 1,
  alloy (one per node) up; `mysql_up` = 1.
- Enforcement did not hide platform metrics: `count by (namespace) (kube_pod_info)` lists every namespace and
  `container_memory_working_set_bytes{namespace="expense"}` returns series.
- Prometheus → Rules: groups `ownership`, `pod_health`, `platform`, `logging_pipeline` and the expense groups;
  no `kubernetes-apps`.
- Grafana → Platform → Pod health → "Namespace owners": `monitoring`, `kube-system` → platform, `expense` → expense.
- Logs: see "Logs → Check after the apply". Traces: see "Traces → Check after the apply".

## Teams and alert ownership

| | Platform team | Expense team |
| --- | --- | --- |
| Owns | the cluster and the monitoring stack (`monitoring`, `kube-system`), the log and trace pipelines, the network between the hops | namespace `expense`, including its MySQL |
| Writes | kps values (root Alertmanager config), generic pod-health rules, Alloy + its pipelines, Loki, Tempo, sampling, the metrics-generator, CloudWatch access, ALB logs bucket, the pipelines' alerts, `DBNetworkGapHigh` (`k8s/platform/`) | its app, its rules, its probes, **its own receiver** and inhibit rules, its **log format** (nginx config), its **tracing** (nginx otel config, backend SDK, `Server-Timing`), its **LogQL alerts**, its MySQL config and alerts, `BackendDBTimeHigh`, its dashboards (`k8s/expense/`) |
| Slack | `#platform-alerts`: platform alerts, unowned namespaces, `[INCIDENT]`, the log and trace pipelines | `#expense-alerts`: everything about namespace `expense`, metric and log alerts |
| E-mail (critical) | `alert_email_platform` | `alert_email_expense` |

**A namespace's owner is its label `team`.** kube-state-metrics exports it (`kube_namespace_labels{label_team}`), the
recording rule `namespace:team:info` turns it into a `team` label, and the generic pod-health rules (written once by
the platform, no namespace filter) attach `team` and `node` to every pod alert. So a crash loop in `expense` is an
expense alert, the same crash loop in an unlabelled namespace is a platform alert. Alloy copies the same namespace
label onto every log stream (`team`).

**Each team declares its own receiver** in its own namespace (`AlertmanagerConfig`,
`k8s/expense/monitoring/alertmanagerconfig.yaml.tftpl`). The platform owns only the root route and never lists a team's
channel:

```text
alert ──► [expense AlertmanagerConfig]  namespace="expense" (added by the Operator), continue: true
          └─► #expense-alerts (+ e-mail if critical)
      ──► root routes, in order (kps values):
          0. every alert except Watchdog | InfoInhibitor → aiops-agent (webhook, continue: true)   v1.5.0
          1. Watchdog | InfoInhibitor                    → null
          2. team set and team != platform               → null   (the team's own route delivered it)
          3. NodeNotReady | ClusterWideImpact | KubeAPIDown | KubeAPIErrorBudgetBurn | KubeletDown | CoreDNSDown
                                                         → platform-incident  [INCIDENT] #platform-alerts + e-mail
          4. severity = critical                         → platform-critical  #platform-alerts + e-mail
          5. everything else                             → platform           #platform-alerts
```

Route 5 is written out on purpose: after a team route has matched, Alertmanager no longer falls back to the root
receiver, so without it a platform alert from a team namespace (e.g. `KubePersistentVolumeFillingUp` in `expense`)
would reach only the team. With it, that alert goes to **both** (the team's disk, the platform's storage).

**Enforced namespace label** (kps values): every series scraped by, and every rule from, an object in a team's
namespace gets `namespace="<that namespace>"`, so even `BackendDown` (an `absent(...)`, which has no labels of its own)
reaches the expense team. The platform's objects in `monitoring` are excluded and keep each pod's real namespace.
**Loki rules are not covered by this**: each LogQL alert sets `team` and `namespace` itself (`scripts/check.sh` checks it).

**Known risk**: an alert that has a `team` label, but whose team has **no** AlertmanagerConfig, is dropped by root
route 2. A new team must ship its AlertmanagerConfig together with its namespace label.

Inhibition (one root cause, one page): critical silences warning of the same alert and namespace; a pod that
crash-loops / can't pull / can't be created / can't be scheduled does not also page `PodNotReady`; a `NodeNotReady`
node silences every `Pod*` / `Container*` alert on it. Team `Down` / SLO alerts are never inhibited.

The expense team adds its own inhibit rules in its AlertmanagerConfig (the Operator adds `namespace="expense"` to
both sides, so they can only mute expense alerts): `MySQLDown` or `MySQLRestarted` mutes the effects
(`BackendCannotReachMySQL`, `BackendErrorLogsHigh`, `BackendDBErrors`, `BackendDBPoolExhausted`,
`BackendDBPoolWaitHigh`, `FrontendServing5xx`, `ProbeFailed`, `PodNotReady`); `MySQLConnectionsRefused` mutes
`MySQLConnectionsNearLimit` and `BackendDBErrors`. `scripts/check.sh` tests them against a real Alertmanager.
Every Slack message also prints the alert's TraceQL (if any) and a dashboard link.

### Verify the routing on the live cluster

The Operator merges the root config and every AlertmanagerConfig into one generated config. Test what really runs,
from the workstation (clone the repo there; the userdata installs `amtool`, `yq` and `jq`):

```bash
scripts/check.sh --live
```

It reads the Secret `alertmanager-kps-alertmanager-generated`, prints the top-level route order (where the team route
sits, and whether it has `continue: true`), then runs these six tests; it also checks that the Loki ruler has loaded
the expense log rules. The exit code is non-zero if anything fails.

| Alert labels | Expected receivers |
|---|---|
| `alertname=PodCrashLooping namespace=expense team=expense severity=warning` | `expense/expense-alerting/expense-slack,aiops-agent,null` |
| `alertname=BackendDown namespace=expense team=expense severity=critical` | `expense/expense-alerting/expense-critical,aiops-agent,null` |
| `alertname=PodCrashLooping namespace=sandbox-a severity=warning` | `aiops-agent,platform` |
| `alertname=ClusterWideImpact team=platform severity=critical` | `aiops-agent,platform-incident` |
| `alertname=NodeNotReady team=platform severity=critical node=x` | `aiops-agent,platform-incident` |
| `alertname=KubePersistentVolumeFillingUp team=platform namespace=expense severity=warning` | `expense/expense-alerting/expense-slack,aiops-agent,platform` |
| `alertname=Watchdog severity=none` *(v1.5.0)* | `null` |
| `alertname=AIOpsAgentDown team=platform namespace=monitoring severity=warning` *(v1.5.0)* | `aiops-agent,platform` (the agent ignores its own `AIOps*` alerts) |

v1.5.0: `aiops-agent` is in every result except Watchdog. That route only **adds** a receiver (`continue: true`):
the Slack and e-mail receivers are exactly those of v1.4.0. With `enable_aiops_agent = false` the results are the
v1.4.0 ones (drop `aiops-agent,`).

`null` in a result means "stop, send nothing more": `expense-slack,null` = expense only. The expected results come
from the offline check (`scripts/check.sh`, below), which emulates the Operator's merge (team route first, with
`namespace="expense"` and `continue: true`). Write the real order down here after the first live run; if the Operator
places the team route differently, adjust the root routes until `--live` passes.

## Logs

```text
container stdout/stderr ─► kubelet ─► /var/log/pods/<ns>_<pod>_<uid>/<container>/<n>.log   (on the node)
  ─► Alloy (DaemonSet, k8s/platform/alloy/config.alloy)
       1 list+watch the pods of its node   2 labels per file   3 read, remember the position
       4 per line: CRI prefix off, probe noise dropped (counted), level -> structured metadata,
         debug lines dropped (counted)
       5 batch 1 MiB / 1 s, compress, push
  ─► Loki (single binary, loki-values.yaml.tftpl): index + chunks in S3, 7 days; ruler every minute
  ─► Grafana: Explore → Loki, dashboards Expense / Logs and Platform / Logging pipeline
  ─► Loki ruler ─► the same Alertmanager ─► the same team routing
```

**Labels** (the index; few labels with few values = few streams): `cluster`, `namespace`, `pod`, `container`, `app`,
`node`, `team`. **Never a label**: the pod UID (only in the file path), request/trace/user ids, `level`, any JSON field;
search those in the line (`| json`, `|=`) or as **structured metadata**: `level` (from the line) and `stream`
(stdout/stderr) travel next to each line, filterable as `{...} | level="error"`, not indexed.

**Formats.** JSON where we own the format: the frontend's nginx writes one JSON object per request
(`k8s/expense/app/frontend.yaml`: numbers unquoted, `x_forwarded_for` = the real client behind the ALB, `request_id`
also sent to the backend as `X-Request-ID`; kubelet and ALB health checks are not logged at all). The backend writes
JSON since image `eks-1.1.0` (pino, the app team's code change): one line per request with `level` (text),
`request_id` (nginx's id), `route` (the metrics label value; `unmatched` for a 404), `res.statusCode`, `responseTime`
(ms); a failed request carries `err.code` in that same line. After `| json`, nested keys flatten with `_`:
`err_code`, `res_statusCode`, `req_method`, `req_url`. Health checks are not logged. Example (a line the eks-1.1.0 code printed in a
local run with an unreachable database; host name as in the cluster, stack shortened):

```json
{"level":"error","time":"2026-12-10T12:53:25.706Z","service":"expense-backend","version":"eks-1.1.0","req":{"method":"POST","url":"/api/auth/signin"},"request_id":"9b1e4d7c2a5f48e3b6d0c8a1f2e3d4c5","res":{"statusCode":500},"err":{"type":"Error","message":"getaddrinfo ENOTFOUND mysql","code":"ENOTFOUND","errno":-3008,"syscall":"getaddrinfo","stack":"Error: getaddrinfo ENOTFOUND mysql ..."},"responseTime":60,"route":"/api/auth/signin","db_host":"mysql","msg":"POST /api/auth/signin failed: ENOTFOUND"}
```

`level` is also structured metadata (Alloy), so `{container="backend"} | level="error"` needs no `| json`; after
`| json` the line's own field is called `level_extracted`. Parse at query time where we don't own the format:
MySQL its own text format (`| pattern`), the nginx error log plain text into the same stream as the JSON
(`| json | __error__=""` keeps the JSON lines). A change to the nginx config rolls the frontend pods by itself
(the `config-hash` annotation, computed by Terraform).

| Alert (owner) | Rule | Channel |
| --- | --- | --- |
| `BackendErrorLogsHigh`, `BackendCannotReachMySQL`, `FrontendServing5xx` (expense) | LogQL, Loki ruler: `k8s/expense/monitoring/loki-rules.yaml` (ConfigMap `loki_rule: "1"`, picked up from any namespace) | #expense-alerts; the Slack text shows the LogQL to paste into Explore |
| `LokiDown`, `AlloyNotOnEveryNode`, `LokiRejectingLogs`, `AlloyCannotSendLogs`, `LokiS3Errors` (platform) | PromQL, Prometheus: `k8s/platform/rules/logging-pipeline.yaml` | #platform-alerts |

Limits (lab values, `loki-values.yaml.tftpl`): 8 MB/s for the tenant (= the cluster), **1 MB/s per stream** (low
on purpose: drill L4), 15 labels per stream. Retention: the compactor deletes after `loki_retention_hours` (168);
the bucket's lifecycle rule deletes anything older than 30 days as a safety net. Chunks leave memory for S3 when
~1.5 MB full, idle 30 min, or 2 h old; the 10Gi volume holds only the WAL and caches.

Alloy UI (the pipeline as a graph, live debugging of each component), from the workstation:

```bash
kubectl -n monitoring port-forward ds/alloy 12345     # then http://localhost:12345 (laptop: ssh -L 12345:localhost:12345 first)
```

**ALB access logs** (optional, `enable_alb_access_logs = true`): the ALB itself writes gzip files into a second
bucket about every 5 minutes, one space-separated line per request, fixed format. Shown in class to compare a
managed service's logs with a pod's; **not** shipped to Loki. `terraform output alb_access_logs` prints the path.

### Check after the apply (logs)

- Frontend: `kubectl -n expense logs deploy/frontend -c frontend --tail=5` prints JSON lines; no `kube-probe` /
  `ELB-HealthChecker` lines.
- Backend: `kubectl -n expense logs deploy/backend --tail=50 | jq -c '{level, msg, request_id, route, status: .res.statusCode}'`
  parses every line; no `/api/health` or `/metrics` lines.
- Loki ready: `kubectl -n monitoring get pods -l app.kubernetes.io/name=loki` (2/2: loki + rules sidecar); its log
  has no `NoCredentialProviders` / `AccessDenied`:
  `kubectl -n monitoring logs statefulset/loki -c loki | grep -iE 'accessdenied|credential'` prints nothing.
- S3: objects appear after the first flush (an index upload within ~15 min; chunks after 30 min idle / 2 h). For the
  demo, from the workstation: `kubectl -n monitoring port-forward svc/loki 3100 &` then
  `curl -X POST localhost:3100/flush`, then `aws s3 ls s3://<loki_bucket output>/ --recursive | tail`.
- Alloy: one Ready pod per node (`kubectl -n monitoring get ds alloy`).
- Grafana → Explore → Loki → `{namespace="expense"}`: containers `frontend`, `nginx-exporter`, `backend`, `mysql`,
  `mysqld-exporter`, labels `namespace, pod, container, app, node, team, cluster`, no UID label; `level` shows as
  structured metadata on error lines.
- `{namespace="expense", container="frontend"} | json | __error__="" | status >= 500` returns only real 5xx.
- The ruler has the expense rules: `scripts/check.sh --live`, or
  `kubectl get --raw /api/v1/namespaces/monitoring/services/loki:3100/proxy/loki/api/v1/rules`.

## Traces

```text
browser ─► ALB ─► frontend nginx  root SERVER span, decides sampling (100 %), sends W3C traceparent to the backend
                    └─► backend   SERVER span (http) ─► request handler span (express) ─► one CLIENT span per MySQL
                                  query (mysql2), same trace_id
  both send OTLP gRPC ─► Service alloy:4317, internalTrafficPolicy: Local (= the Alloy pod on the same node)
  ─► Alloy (k8s/platform/alloy/config.alloy): otelcol.receiver.otlp ─► k8sattributes (namespace, pod, node)
       ─► batch ─► otelcol.exporter.otlp (memory queue only: Tempo down = spans retried, then dropped)
  ─► Tempo (single binary, tempo-values.yaml.tftpl): WAL on a 10Gi PVC, blocks in S3, 72 h
       └─► metrics-generator ─► remote write ─► Prometheus: traces_spanmetrics_*, traces_service_graph_*
  ─► Grafana: Explore → Tempo (TraceQL, trace view, service graph), dashboards Expense / Request journey
     and Platform / Tracing pipeline
```

**Where ids live**: `trace_id`, `span_id`, `request_id` and the ALB's Amazon trace id are **never** metric or Loki
labels (one series per request). They are in log lines (nginx and backend JSON: `trace_id`), in exemplars and in
spans. Links:

| From | To | How |
| --- | --- | --- |
| a Loki log line | its trace | derived field `TraceID` (`"trace_id":"…"` in the line) |
| a slow query in the MySQL slow log | its trace | derived field `TraceID (SQL)`: the backend adds `/*traceparent='00-<trace_id>-…'*/` to every query (sqlcommenter), the slow log keeps it |
| a span | its log lines | Tempo datasource "logs for this span" (Loki, `trace_id`) |
| a latency panel | one slow request's trace | exemplars on `http_request_duration_seconds`, `db_query_duration_seconds`, `db_pool_acquire_seconds` and Tempo's span metrics (backend `/metrics` is served as OpenMetrics) |
| a request in DevTools | its logs and ALB line | response headers `X-Request-ID` (search it in Loki as a line filter), `X-Amzn-Trace-Id` (`scripts/alb-request.sh`), `Server-Timing` (app, db, dbwait) |

| Alert (owner) | Rule | Channel |
| --- | --- | --- |
| `TempoDown`, `AlloyCannotSendSpans`, `TempoDiscardingSpans` (platform) | `k8s/platform/rules/tracing-pipeline.yaml` | #platform-alerts |
| `DBNetworkGapHigh` (platform: client time − MySQL server time > 20 ms) | `k8s/platform/rules/latency-ownership.yaml` | #platform-alerts |
| `BackendDBTimeHigh` (expense: MySQL's own time per statement > 50 ms) | `k8s/expense/monitoring/latency-rules.yaml` | #expense-alerts |

### Check after the apply (traces)

- Tempo ready: `kubectl -n monitoring get pods -l app.kubernetes.io/name=tempo` (1/1); no credential errors:
  `kubectl -n monitoring logs statefulset/tempo | grep -iE 'accessdenied|credential'` prints nothing; blocks in S3
  after the first flush (`aws s3 ls s3://<tempo_bucket output>/ --recursive | tail`).
- `kubectl -n monitoring get svc alloy -o jsonpath='{.spec.internalTrafficPolicy}'` prints `Local`; ports 4317/4318.
- Open `https://expense.<domain>`, sign in, add an expense. Grafana → Explore → Tempo → Search, service
  `expense-frontend`: one trace per request with ≥ 4 spans; backend spans carry `k8s.namespace.name=expense`.
- Explore → Loki → `{namespace="expense", container=~"frontend|backend"} |= "<trace_id>"` shows the nginx and
  the backend line of that request; the `TraceID` link on each opens the trace. Click from an `/api/` line:
  nginx lines of static files and of `/api/health/` have `trace_id` "" and no link, by design (nginx didn't
  trace them; `frontend.yaml`, `$traced`).
- Prometheus: `traces_service_graph_request_total` and `traces_spanmetrics_calls_total` return series.
- DevTools → Network → an `/api/` response has `Server-Timing`, `X-Request-ID`, `X-Amzn-Trace-Id`.

### Class timing vs production timing

The alert timings are set for a live class: every break should reach Slack within about 2-3 minutes and
`[RESOLVED]` about as fast after the undo. Most alerting rules have `for: 1m` (the slow ones `for: 2m`), the
drill alerts built on an average or a ratio use 2-minute windows (`…:avg2m`, `…:ratio_rate2m`, `…:p99_2m`,
`…:rate2m`), and Alertmanager waits `group_wait: 10s`, `group_interval: 1m`. In production these make alerts
noisy: a short blip pages someone. Each changed rule keeps its production value in a comment
(`# class value; production: for: <old>`), and the Alertmanager configs name theirs (30s / 5m). Kept as they
were: the SLO slow burn (15m) and the 15-day budget alert (their windows are the SLO maths) and
`CertExpiringSoon` (1h). `scripts/check.sh` fails if any other rule waits longer than 2m.

### Grafana password

Grafana reads `admin-password` from Secret `grafana-admin` only when it creates its database, and that database
now survives restarts (PVC `grafana`, 1Gi gp3). After changing the password in `k8s/platform/grafana-admin.yaml`
and applying, set it in the running Grafana too:

```bash
kubectl -n monitoring exec deploy/grafana -c grafana -- grafana cli admin reset-admin-password '<new password>'
```

`scripts/check.sh --live` signs in with the Secret's value, so the two must match. A Grafana restart is
`Recreate` (the volume is ReadWriteOnce): a few seconds offline, then everyone is still signed in.

## Where the time goes (the breakdown model)

```text
Browser ──────────────────────────────────────────────── total (k6 / DevTools)
  ALB ────────────────────────────────────────────── req_proc + target_proc + resp_proc   (access log)
    nginx ─────────────────────────────────────── $request_time / nginx span
      backend ────────────────────────────── responseTime / backend span / http histogram
        pool wait ─────────────────── db_wait_ms / db_pool_acquire_seconds
        mysql2 client ─────────────── db_ms / mysql2 spans / db_query_duration_seconds
          MySQL server ──────── performance_schema
```

| Segment | Formula | Kind |
| --- | --- | --- |
| Internet (browser ↔ ALB) | browser total − (ALB's 3 times) | network |
| ALB itself | `request_processing_time + response_processing_time` | AWS |
| ALB → frontend pod | `target_processing_time − nginx request_time` (ALB stops at the first header byte, nginx at the last byte: approximate) | network |
| nginx itself | `request_time − upstream_response_time` | ours |
| nginx → backend | `upstream_response_time − backend responseTime`; the connect part directly = `upstream_connect_time`; in a trace: nginx span − backend span | network |
| backend code | `responseTime − db_ms − db_wait_ms`; in a trace: the backend span's self time | ours |
| pool wait | `db_wait_ms` / `db_pool_acquire_seconds` | ours |
| backend → MySQL | DB query time − MySQL server time | network |
| MySQL | performance_schema server time | ours |

**Rules** (also in the dashboard descriptions):

- Subtract **per request** (one trace, one log line) or subtract **averages** (sum / count). Never subtract
  percentiles: p99(total) − p99(app) is not the p99 of anything.
- Subtract **durations**, never start times taken on different pods (their clocks differ).
- Inside the VPC expect 0.1–2 ms per network hop; small negatives at millisecond resolution are normal.

Where each number comes from:

| Source | What | Where |
| --- | --- | --- |
| k6 `load/journey.js`, DevTools | the client's total and its phases (DNS, connect, TLS, waiting, receiving) | workstation / laptop |
| ALB access logs | `request_processing_time`, `target_processing_time`, `response_processing_time` per request (S3, every ~5 min) | `scripts/alb-request.sh "<X-Amzn-Trace-Id>"` (last 15 min; `--minutes N` or `--at TIME` for older), optional Athena: `docs/athena-alb.sql` |
| CloudWatch (Grafana datasource) | `TargetResponseTime`, request counts, 5xx of the ALB, 1-minute averages | Expense / Request journey |
| nginx JSON log | `request_time`, `upstream_connect_time`, `upstream_header_time`, `upstream_response_time`, `trace_id`, `amzn_trace_id` | Loki |
| backend | `responseTime`, `db_ms`, `db_wait_ms` (log line), `Server-Timing`, `http_request_duration_seconds`, `db_query_duration_seconds`, `db_pool_acquire_seconds` | Loki, Prometheus |
| traces | every span's duration, per request | Tempo |
| MySQL | `performance_schema` per statement digest (mysqld-exporter), slow query log | Prometheus, Loki |

The dashboard **Expense / Request journey** puts the averages side by side (one bar per segment), with the CloudWatch
ALB numbers, exemplars, span metrics and the service graph.
All sources count the same requests: `/api/` only, without `/api/health/*`, `/api/debug/*` and the blackbox probe.
CloudWatch has no path filter, so the ALB has a second target group for the app host's `/api/*`,
`expense-frontend-api` (listener rule ahead of the host rule; TargetGroupBinding `frontend-api` on the same frontend
Service): the ALB source of the segments is that group, not the frontend group with its pages and static files.
"Requests in the window" shows how many requests each average is built from (ALB `/api` next to ALB all paths).
Averages only subtract if they count the same requests: a segment shows a number only while the counts of its sources
agree within 10 % and none is under 30, otherwise "not enough matching requests" (seen live: ALB 43, nginx 7, backend
histogram 2 gave negative segments). The
CloudWatch dimensions LoadBalancer and TargetGroup are written into every CloudWatch query by Terraform (outputs
`alb_arn_suffix`, `frontend_tg_arn_suffix`, `frontend_api_tg_arn_suffix`), as literal values, not dashboard
variables.

## Database observability

| Signal | What | Where |
| --- | --- | --- |
| Slow query log | queries ≥ 0.5 s (and without an index, throttled), written to a file on an `emptyDir`, printed by the streaming sidecar `slow-log` (`tail -F`); Alloy joins each multi-line entry (`stage.multiline`) | Loki `{namespace="expense", container="slow-log"}` |
| Error log | stderr of container `mysql`; `log_error_verbosity=3` (access denied, aborted connections), `innodb_print_all_deadlocks` | Loki `{namespace="expense", container="mysql"}` |
| Server metrics | connections and limit (`max_connections = 50`, small on purpose), threads running, aborted/refused connections, row lock waits, deadlocks, buffer pool hit ratio, slow queries, uptime, processlist, performance_schema per digest | Prometheus (mysqld-exporter) |
| Client metrics | pool size / in use / waiting, `db_pool_acquire_seconds`, `db_query_duration_seconds`, `db_errors_total{code}` | Prometheus (backend) |

The MySQL config is the ConfigMap `mysql-config` (`zz-lab.cnf`, mounted into the image's `conf.d`). All MySQL alerts
are `team: expense` (in this lab the app team owns its database; with RDS or a DBA team that changes):
`MySQLConnectionsNearLimit` (> 80 % of `max_connections` for 2 min), `MySQLConnectionsRefused`,
`MySQLAuthFailures`, `MySQLThreadsRunningHigh`, `MySQLLongRunningQuery`, `MySQLRowLockWaits`, `MySQLDeadlocks`,
`MySQLBufferPoolHitLow`, `MySQLSlowQueriesHigh`, `MySQLRestarted`, `BackendDBPoolExhausted`, `BackendDBPoolWaitHigh`,
`BackendDBErrors` (group `expense_mysql`), and the log alerts `MySQLSlowQueryLogged`, `MySQLAccessDeniedLogged`,
`MySQLDeadlockLogged` (group `expense_mysql_logs`). A full volume is the generic platform rule `PVCAlmostFull`,
routed to the namespace's team. Dashboard: **Expense / MySQL**.

**Debug routes.** Every backend debug route is under `/api/debug/`: the drill endpoints (`ENABLE_DEBUG_ENDPOINTS`)
and the older fault-injection API (`ENABLE_DEBUG_API`), both `false` by default (written out in `backend.yaml`).
Two layers keep them private:

1. nginx answers `/api/debug` and `/api/debug/...` with its own 404 in **any letter case** (`location ~*
   ^/api/debug(/|$)` in `frontend.yaml`). A plain prefix location would be case-sensitive while Express matches
   routes case-insensitively, so `/api/Debug/...` would reach the backend. `scripts/check.sh --live` checks
   `/api/debug/x`, `/api/Debug/x`, `/API/DEBUG/X` through the ALB.
2. Every debug route needs the header `X-Debug-Token` (env `DEBUG_TOKEN` from Secret `mysql-credentials`, a lab
   value); without it: 401. The backend refuses to start with a debug switch on and no token.

The drills turn the endpoints on (`drills/db/debug-endpoints.sh`) and call the backend Service from inside the
cluster with the token (`drills/db/drill-curl.sh`, which reads it from the Secret).

**Export.** `GET /api/expenses/export` (backend `eks-1.2.0`) is a normal, signed-in route through the ALB: all of
the user's expenses as JSON, or CSV with `?format=csv`, capped at 50,000 rows. Drill D12 downloads it from a laptop
to separate server time from download time.

## Drills

Failure drills, applied by hand with `kubectl` from the workstation, never by Terraform: [drills/README.md](drills/README.md)
(15 metric drills: crash loop, image pull, OOM, missing Secret key, unschedulable, readiness, scaled to zero, MySQL down,
failed Job, pending PVC, CPU throttling, memory near limit, unowned namespace, cluster-wide incident, node down;
9 log drills L1–L9: list+watch, the files on the node, logs outlive pods, a noisy stream, drop rules, MySQL down in
the logs, Loki down, formats, follow one request; 10 trace drills T1–T10 in `drills/traces/`: first trace, follow one
request, broken propagation, network delay to the DB and to the backend (`netem.sh`; pre-check every node with
`check-netem.sh`), slow DB server, sampling, Tempo
down, internet vs cluster, keep-alive; 20 database drills D01–D20 in `drills/db/`: connections, auth failures,
missing index, lock waits, deadlock, pool exhaustion and leak, long queries, N+1, CPU, big response (the export
through the ALB), buffer pool,
restart, unreachable DB, disk filling, app errors, wrong password, a game day, and a sign-up burst). `drills/README.md` has the
**integrated drill matrix**: for every drill, which metrics, logs, traces, exemplars and alerts show it, and the
order to investigate.

```bash
terraform output drills                     # ssh to the workstation, clone, first drill
kubectl apply -f drills/01-crashloop.yaml   # PodCrashLooping in #expense-alerts after 2-3 min
kubectl delete -f drills/01-crashloop.yaml
```

## Load test

k6 Jobs (`k8s/expense/loadtest/k6-{smoke,steady,spike,mixed}.yaml`) call the frontend Service inside the cluster
(`http://frontend.expense.svc.cluster.local`, no domain). Not applied by Terraform:

```bash
kubectl apply -f k8s/expense/loadtest/k6-smoke.yaml
kubectl -n expense logs -f job/k6-smoke
kubectl -n expense delete job k6-smoke      # before running the same profile again
```

The Jobs are generated from `monitoring/loadtest/expense-load.js`: after changing the script run
`python3 monitoring/loadtest/gen-k6-manifests.py` and commit the four files.

### Where the time goes, from the client: `load/journey.js`

Runs **outside** the cluster, through the ALB, once from the workstation (inside AWS) and once from a laptop (a real
internet path). The server's time is the same in both; the difference is the network. The workstation userdata
installs k6 (RHEL 9) from the k6 package repository (`ws-check` and `scripts/check.sh --live` show `k6 version`); by
hand, the same commands:

```bash
sudo dnf install -y https://dl.k6.io/rpm/repo.rpm
sudo dnf install -y k6
k6 version
```

(laptop: `winget install k6 --source winget` on Windows, `brew install k6` on macOS.) Then:

```bash
k6 run -e DOMAIN="$DOMAIN" --summary-trend-stats "avg,p(50),p(95),p(99)" load/journey.js
k6 run -e DOMAIN="$DOMAIN" -e DURATION=30m load/journey.js    # longer traffic for drills, dashboards and alerts
```

5 VUs, about 1 request/s each, for `DURATION` (`-e DURATION=30m`; default `3m`, any k6 duration such as `90s` or
`1h`): `GET /api/expenses` and a valid `POST /api/expenses`. Each VU has its own
`k6-journey-*@lab.local` user (so the VU count stays 5), signed up one after the other in k6's `setup()` **before**
the measured run: five
sign-ups at the same instant queue their password hashes on the backend's one thread (drill D20) and spoiled the
first minutes' averages and p99. The summary shows k6's phases (`http_req_blocked`, `connecting`,
`tls_handshaking`, `sending`, `waiting`, `receiving`) and, parsed from each response's `Server-Timing`, the Trends
`server_app_ms`, `server_db_ms`, `server_dbwait_ms` and `internet_and_alb_ms` (= waiting − app). Compare the
**averages** of the two runs. No per-request id is used as a k6 tag.

Scenario `export` (drill D12): `k6 run -e DOMAIN="$DOMAIN" -e SCENARIO=export [-e FORMAT=json] load/journey.js`, from a
laptop. 1 VU signs in as the seeded `drill-user@lab.local` (`drills/db/seed.yaml`) and downloads
`GET /api/expenses/export` (50,000 rows: ~4.2 MB CSV, ~12 MB JSON) for 2 minutes; `export_body_kb` shows the size.
`http_req_receiving` against `server_app_ms` is the point.

Scenario `signup-burst` (drill D20): `k6 run -e DOMAIN="$DOMAIN" -e SCENARIO=signup-burst -e N=5 load/journey.js`.
N VUs (default 5, `N=1` for the baseline) sign up once each, all at the same instant; one line per sign-up with its
duration, the backend's time and its `X-Request-ID`.

## Changing something

Edit the file in `k8s/` (or the variable in `terraform.tfvars`), then `terraform plan` / `terraform apply`. That is the
only way in: a `kubectl edit` on a Terraform-managed object shows up as drift in the next `terraform plan`.

- `k8s/expense/app/frontend.yaml` ConfigMap (nginx, its log format): `terraform apply` rolls the frontend pods by
  itself (config-hash annotation; 2 replicas + PDB, no downtime). Run `scripts/check.sh` first: it runs `nginx -t`.
- `k8s/platform/alloy/config.alloy`: `terraform apply` rolls the Alloy DaemonSet (the chart's `checksum/config`).
  Check it first: `alloy fmt --test` and `alloy validate` (both in `scripts/check.sh`).
- `k8s/expense/monitoring/loki-rules.yaml`: the Loki rules sidecar reloads it within a minute, no restart.
- `k8s/expense/app/mysql.yaml` ConfigMap `mysql-config`: MySQL reads it only at start. `terraform apply` rolls
  `mysql-0` by itself (a config hash on the pod template, like the frontend's): a short outage, `MySQLRestarted`
  fires once on purpose. The memory settings there are a budget: change them together with the container's
  request/limit (768Mi / 1536Mi) and `monitoring/versions.md` "Resource requests budget".
- Sampling: 100 % in this lab, decided by nginx (`otel_trace on;` in the frontend ConfigMap); the backend follows the
  parent's decision. Drill T7 shows a 10 % setting.
- MySQL passwords and the exporter user are read only on the first start of an empty volume. Every apply from zero
  starts empty; on a running stack a change needs a new PVC (`kubectl -n expense delete pvc data-mysql-0`, then
  restart `mysql-0`: the database starts empty).
- A new chart version (`kps_chart_version`, `blackbox_chart_version`, `loki_chart_version`, `alloy_chart_version`,
  `tempo_chart_version`):
  check the values keys first (`monitoring/versions.md`). Helm installs CRDs on first install only.

## Tests

Terraform, on the laptop:

```bash
cd terraform && terraform fmt -check -recursive && terraform init -backend=false && terraform validate && cd ..
```

Monitoring and logging config, on the workstation (no cluster needed, only internet to fetch the charts; the
`nginx -t` step runs a short-lived pod with the frontend image `eks-1.1.0` there, so push that image first):

```bash
scripts/check.sh
```

| Check | What it does |
|---|---|
| 1. rules | extracts `.spec` from the six PrometheusRules (promtool can't read the object) → `promtool check rules` + `promtool test rules` (`monitoring/tests/*-test.yml`); every alert has a `team` label |
| 2. kps | `helm template` of kube-prometheus-stack (version from `terraform/variables.tf`) with `kps-values.yaml.tftpl` rendered with sample domain/e-mails; asserts the namespace enforcement, AlertmanagerConfig selector, `OnNamespace` matcher, no `kubernetesApps` rules, KSM `team` label allowlist, the Loki datasource with both derived fields, the Tempo and CloudWatch datasources, exemplar storage, remote-write receiver, Grafana's service account |
| 3. alertmanager | extracts the Alertmanager config from that render → `amtool check-config` |
| 4. routes | merges the expense AlertmanagerConfig into the root config the way the Operator does → `amtool check-config` + the six route tests above; then starts that config in a local `alertmanager` (127.0.0.1, a few seconds), posts alerts and checks which are inhibited (`MySQLDown` mutes its effects, `MySQLConnectionsRefused` mutes `MySQLConnectionsNearLimit`, another namespace and an unrelated alert stay active) |
| 5. logs | `helm template` of Loki (rendered `loki-values.yaml.tftpl`) and Alloy (with `config.alloy`) + assertions (one StatefulSet, Service `loki:3100`, rules sidecar, tenantless, retention, ruler URL, no access keys, Alloy rolls on config change); `alloy fmt --test` + `alloy validate`; the LogQL rules through `lokitool rules lint` / `check` and their `team`/`namespace` labels; `nginx -t` of the frontend's `default.conf` with the image's own nginx |
| 6. dashboards | every dashboard query parses: PromQL with promtool, LogQL with lokitool |
| 7. traces | `helm template` of Tempo (rendered `tempo-values.yaml.tftpl`) + assertions (one StatefulSet, ports 3200/4317, S3 bucket + region, retention 72 h, metrics-generator remote write, no access keys); the Alloy Service has 4317/4318 and `internalTrafficPolicy: Local` |

It prints `PASS`/`FAIL` per check, lists the failed ones at the end and exits non-zero if any failed.

`pod-health-test.yml` fires every pod-health alert and checks its `team` and `node` labels, plus the negative cases
(a Succeeded pod is not "not ready", spec = available is quiet, an unlabelled namespace gives alerts without `team`).
`logging-pipeline-test.yml` fires each pipeline alert and checks that a healthy pipeline (and a missing object on
S3 GetObject) fires nothing. `tracing-pipeline-test.yml` (Tempo down, spans queued / dropped, spans discarded, a
healthy pipeline), `latency-ownership-test.yml` (network gap vs MySQL's own time: the right team, never both) and
`expense-mysql-test.yml` (one case per database drill, and a healthy database that fires nothing) do the same for
the new rules; `pod-health-test.yml` also covers `PVCAlmostFull`.

The inhibition test needs the `alertmanager` binary next to `amtool` (the workstation has it in
`/opt/alertmanager/`, linked into `/usr/local/bin`); without it that check fails and says so.

## Destroy

**1. On the workstation** (it has `kubectl` for the cluster): the cleanup that used to stop a destroy halfway.

```bash
cd ~/expense-infra-eks-v1.5.0 && git pull
bash scripts/pre-destroy.sh          # safe to run again
```

It copies the AIOps agent's incident files to `../expense-incidents` (if that clone exists there; the agent's
PVC is deleted), deletes the drills, and deletes the 5 TargetGroupBindings while the LB controller still runs,
so it deregisters the pods and releases the finalizers (it removes a finalizer itself if one is still there after
5 minutes).

**2. On the laptop** (it has the Terraform state):

```bash
cd terraform
terraform state rm 'grafana_service_account_token.aiops_agent[0]' 'grafana_service_account.aiops_agent[0]'
terraform plan -destroy -out destroy.tfplan     # review: only "destroy"
terraform apply destroy.tfplan
```

The `state rm` is needed because step 1 removed the grafana binding: Grafana's URL now answers 503, and the
destroy would fail with `Error reading service account`. The service account lives in Grafana's own database,
which the destroy deletes. (If `state rm` says `No matching objects found`, they are already gone: go on.)

Terraform removes it in reverse: our manifests (target group bindings deregister their pods while the LB controller,
its IAM access and the target groups still exist) → Helm releases → namespaces
(PVCs with their EBS volumes, while the EBS CSI driver still runs; then a 60 s pause for the volume deletions) → LB
controller, workstation → cluster. The Loki, Tempo and ALB-logs buckets are emptied and deleted (`force_destroy`).
MySQL, Prometheus, Alertmanager, Loki and Tempo PVCs are deleted with their StatefulSets.

**If the destroy stops on a TargetGroupBinding** (`timeout while waiting for resource to be gone` after 5 minutes, on
`kubectl_manifest.frontend_tgb` (bindings `frontend` and `frontend-api`) or `platform_tgbs`): its finalizer is waiting for the LB controller. Terraform keeps
the workstation until every namespace is gone, so from the workstation:

```bash
kubectl -n kube-system logs deploy/aws-load-balancer-controller --tail=100     # why: save this, report it
kubectl get targetgroupbindings -A
kubectl -n expense patch targetgroupbinding frontend --type=merge -p '{"metadata":{"finalizers":null}}'
kubectl -n expense patch targetgroupbinding frontend-api --type=merge -p '{"metadata":{"finalizers":null}}'
# (namespace monitoring: grafana, prometheus, alertmanager the same way)
```

then run `terraform destroy` again. Removing the finalizer by hand can leave pod IPs registered in a target group;
the target group itself is deleted a moment later by the same destroy.

Drill leftovers are deleted with their namespaces. After the destroy: no EBS volumes tagged with the cluster, no ENIs
of the VPC, no Route 53 records `<host>.<domain>`, no `expense-loki-*`, `expense-tempo-*`, `expense-alb-logs-*`
bucket left.

**3. Check on the laptop** (AWS CLI only; each command should print nothing, `[]` or `0`):

```bash
terraform state list | wc -l                                          # 0
aws eks list-clusters --region us-east-1 --query 'clusters[?@==`expense-eks`]'
aws ec2 describe-volumes --region us-east-1 \
  --filters Name=tag-key,Values=kubernetes.io/cluster/expense-eks --query 'Volumes[].VolumeId'
aws elbv2 describe-load-balancers --region us-east-1 --query 'LoadBalancers[?starts_with(LoadBalancerName,`expense`)].LoadBalancerName'
aws elbv2 describe-target-groups --region us-east-1 --query 'TargetGroups[?starts_with(TargetGroupName,`expense`)].TargetGroupName'
aws s3 ls | grep -E 'expense-(loki|tempo|alb-logs)'
aws iam get-role --role-name expense-eks-aiops-agent 2>&1 | grep -c NoSuchEntity   # 1 = gone
```

Anything left over: delete it in the console (it costs money), then note what it was. The AIOps agent's incident
store (its PVC) is gone with the cluster; the RCAs you committed to `expense-incidents` stay, and a new agent reads
them again after the next apply.

Cost: about USD 0.36/hour while it runs with the default On-Demand nodes, about USD 0.31 with Spot (EKS control
plane, NAT, nodes, ALB, workstation; S3 for logs and traces and the CloudWatch API calls of the dashboard are cents).
Destroy after every class. The nodes (default `node_instance_type` t3.medium, 2 nodes, us-east-1, Linux; checked
2026-12-14 with `aws pricing get-products` and `aws ec2 describe-spot-price-history`):

| `node_capacity_type` | per node | 2 nodes |
| --- | --- | --- |
| `ON_DEMAND` (default) | USD 0.0416/hour | USD 0.083/hour |
| `SPOT` | USD 0.016-0.020/hour (by zone; changes) | about USD 0.035/hour |

### Spot

`node_capacity_type = "SPOT"` saves about USD 0.05/hour, but AWS can take a Spot node back at two minutes' notice.
Seen live: two reclaims in 30 minutes. The node group replaced each node, and meanwhile all app pods squeezed onto
the remaining node (97 % of its memory requested), Tempo and Alertmanager stayed **Pending** (their EBS volumes are
in the other zone: a volume can't move zones), Grafana logged everyone out, counters reset and caches were cold.
Default is therefore `ON_DEMAND`.

A StatefulSet pod Pending with `volume node affinity conflict`: give it a new, empty volume in a zone it can run in.
For a Helm StatefulSet (`tempo`, `loki`):

```bash
kubectl -n monitoring scale statefulset tempo --replicas=0
kubectl -n monitoring delete pvc <its PVC>        # kubectl -n monitoring get pvc: the one of the Pending pod
kubectl -n monitoring scale statefulset tempo --replicas=1
```

Prometheus and Alertmanager belong to the Operator, which puts the replica count back: delete the PVC
(`--wait=false`), then the Pending pod; the StatefulSet recreates both in a schedulable zone
(`WaitForFirstConsumer`). Either way the data on the old volume is gone (traces, alert silences). **Never** do this
for MySQL with data you need: there the fix is a node in the volume's zone.

## Layout

```text
terraform/        the stack: VPC, EKS, ALB (+ access logs bucket), workstation; k8s-platform.tf, logging.tf,
                  tracing.tf (Tempo), cloudwatch.tf (Grafana's read-only role), k8s-expense.tf (inside the cluster)
k8s/platform/     namespaces, Grafana login, kps / blackbox / Loki / Alloy / Tempo values, alloy/config.alloy,
                  pod-health, logging-pipeline, tracing-pipeline and latency-ownership rules, ServiceMonitors,
                  UI target group bindings, dashboards
k8s/expense/      app (MySQL + slow-log sidecar + config, backend, frontend, PDBs, TGB, lab Secrets), monitoring
                  (ServiceMonitors, ScrapeConfigs, rules, latency rules, LogQL rules, AlertmanagerConfig),
                  dashboards, k6 load test Jobs
drills/           15 failure drills + drills/logs/ L1-L9 + drills/traces/ T1-T10 + drills/db/ D01-D20 (by hand,
                  kubectl); README.md has the integrated drill matrix
load/             journey.js: k6 from outside the cluster, per-phase and Server-Timing trends
agent/            (v1.5.0) the AIOps agent: Python (FastAPI, correlator, Bedrock investigator, read-only tools), tests,
                  Dockerfile
k8s/platform/aiops-agent/  (v1.5.0) its RBAC (read-only), Deployment/Service/PVC, NetworkPolicy, ServiceMonitor + alerts
docs/             aiops-agent.md (v1.5.0: usage, setup, maintenance), aiops-agent-spec.md (its design),
                  athena-alb.sql: optional Athena table over the ALB access logs + example queries
monitoring/       rule unit tests, k6 script and generator, pinned versions and verified metric names
scripts/          check.sh: static checks of rules, kps values, Alertmanager routing and inhibition, Loki/Alloy,
                  LogQL, nginx, dashboards, Tempo (--live: real routing and inhibition, Loki ruler);
                  alb-request.sh: one request's ALB times by its X-Amzn-Trace-Id;
                  check-aiops-rbac.sh: proves the agent is read-only (kubectl can-i, IAM simulation);
                  replay-alert.sh: posts a saved alert to the agent
                  get-incidents.sh: copies the agent's RCA files for you to commit
```
