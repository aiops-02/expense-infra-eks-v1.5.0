# Monitoring: pinned versions

Pinned on 2026-12-08 (v1.2), re-checked for v1.3 on 2026-12-09, logs added for v1.3.0 on 2026-12-10, traces and
database observability added for v1.4.0 on 2026-12-12: each is the latest stable release on that day
(GitHub releases of `prometheus-community/helm-charts`, Docker Hub tags). Charts were pulled from the OCI registry
`oci://ghcr.io/prometheus-community/charts/<chart>` and their `values.yaml`, templates and CRDs read to confirm
every key used in `k8s/platform/kps-values.yaml.tftpl` and `k8s/platform/blackbox-values.yaml`.

Terraform installs everything (`terraform/k8s-platform.tf`, `terraform/logging.tf`, `terraform/tracing.tf`,
`terraform/k8s-expense.tf`). The chart versions are the variables `kps_chart_version`, `blackbox_chart_version`,
`loki_chart_version`, `alloy_chart_version` and `tempo_chart_version` (`terraform/variables.tf`; keep them in step with
the table below). The Loki and Tempo charts come from `https://grafana-community.github.io/helm-charts` (Tempo moved
there like Loki; chart `tempo`, the single binary, not `tempo-distributed`), Alloy from
`https://grafana.github.io/helm-charts`.

| Component | Version | Notes |
| --- | --- | --- |
| `prometheus-community/kube-prometheus-stack` | **94.5.0** | Operator v0.95.2, Prometheus v3.16.0, Alertmanager v0.35.1, Grafana chart 14.7.1, kube-state-metrics chart 9.1.1, node-exporter chart 6.0.0 |
| `prometheus-community/prometheus-blackbox-exporter` | **12.1.0** | blackbox_exporter v0.30.0 |
| `prom/mysqld-exporter` | **v0.21.0** | `k8s/expense/app/mysql.yaml` (sidecar image). Collectors added in v1.4.0: § Database |
| `mysql` (expense-mysql image base) | **8.4.13** | `FROM mysql:8.4.13`; config `zz-lab.cnf` from ConfigMap `mysql-config` into `/etc/mysql/conf.d/` (subPath); `drills/db/seed.yaml` uses the same image as a client |
| `nginx/nginx-prometheus-exporter` | **1.5.4** | `k8s/expense/app/frontend.yaml` (sidecar image) |
| `aws-load-balancer-controller` (Terraform) | **3.7.0** | controller v3.7.0. `TargetGroupBinding` `elbv2.k8s.aws/v1beta1` has `spec.targetGroupName` (only `serviceRef` required): checked in the chart's `crds/crds.yaml` |
| `grafana/k6` | **2.4.0** | `k8s/expense/loadtest/k6-<profile>.yaml`. k6 v2 removed `externally-controlled`, `k6 login`, `--no-summary`: none used by the script |
| Terraform provider `alekc/kubectl` | **~> 2.4** (2.4.1 at build time) | `lazy_load = true` (providers.tf): the first plan, before the cluster exists, has no host yet. `kubectl_manifest` (server-side apply, no cluster access or CRDs at plan time), `kubectl_file_documents` (skips empty and comment-only documents). 2.4.1 waits for Deployment **and StatefulSet** rollouts (`wait_for_rollout`, default true) and compares Secret `stringData` as `data` (no drift). Read in the provider source at tag v2.4.1 |
| Terraform provider `hashicorp/time` | **~> 0.13** | `time_sleep.volume_cleanup`: 60 s pause on destroy only |
| Workstation: `promtool`, `amtool`, `yq` | **v3.16.0**, **v0.35.1**, **v4.54.3** | `prometheus_version`, `alertmanager_version`, `yq_version` (`terraform/variables.tf`), installed by the userdata from the GitHub releases into `/opt/<tool>-<version>` (checksum-verified). promtool/amtool match the kps chart's Prometheus/Alertmanager. Used by `scripts/check.sh` |
| `grafana-community/loki` (Helm) | **22.0.0** | Loki **3.7.11** (`loki_chart_version`). The community chart that replaced `grafana/loki`; `deploymentMode: Monolithic` is its name for the single binary |
| `grafana/alloy` (Helm) | **1.16.1** | Alloy **v1.22.1** (`alloy_chart_version`) |
| Workstation: `lokitool`, `alloy` | **v3.7.11**, **v1.22.1** | `loki_version`, `alloy_version`; from the GitHub release zips (`lokitool-linux-<arch>.zip`, `alloy-linux-<arch>.zip`), checked against the release `SHA256SUMS`, into `/opt/<tool>-<version>`. Used by `scripts/check.sh` (LogQL rules and dashboard queries, `alloy fmt` / `validate`) |
| Frontend image `joindevops/expense-frontend:eks-1.0.0` | nginx **1.30.8** (alpine) | its `nginx.conf` includes `conf.d/*.conf` inside `http {}`: `log_format`, `map` and `access_log` in our `default.conf` are valid there (`nginx -t` in `scripts/check.sh`) |
| Backend image `joindevops/expense-backend:eks-1.1.0` | Node.js 24.23.0 (alpine), JSON logs (pino 10.4.0, pino-http 11.0.0) | built from `expense-backend-v1.1` (the app team's code change; `eks-1.0.0` wrote plain text). One JSON line per finished request on stdout. Fields: `time` (ISO), `level` (text: info / warn / error; 5xx → error, 4xx → warn), `msg` (`POST /api/expenses 201`, `POST /api/auth/signin failed: ENOTFOUND`), `service`, `version` (= `APP_REF`), `request_id` (nginx's `X-Request-ID`, echoed in the response), `req.method`, `req.url`, `route` (the `route` label of `http_requests_total`; `unmatched` for a 404 or a malformed body), `res.statusCode`, `responseTime` (ms); a failed request carries `err.{type,message,code,errno,syscall,stack}` and, for DB errors, `db_host` in **that same line** (no separate error line). Not logged: `/api/health/*`, `/metrics`, bodies, headers, SQL text. Shutdown: msg `SIGTERM received, shutting down ...`, `shutdown complete`. `LOG_LEVEL` (default info) |
| LogQL names of the backend fields (checked with Loki 3.7.11 on real lines) | after `\| json` | `err_code`, `err_message`, `err_type`, `res_statusCode`, `req_method`, `req_url`, `responseTime`, `route`, `request_id`, `db_host`. The JSON `level` becomes `level_extracted` (the name `level` is taken by Alloy's structured metadata, which `\| level="error"` filters without `\| json`). MySQL scaled to 0: `err_code="ENOTFOUND"` (`getaddrinfo ENOTFOUND mysql`: the headless Service has no address) |
| Drill images | `busybox:1.36`, `polinux/stress`, `nginx:1.27-alpine`, `nicolaka/netshoot:v0.13`, `curlimages/curl`, `mysql:8.4.13` | `drills/`, `drills/logs/`, `drills/traces/netem.sh` (ephemeral container, `--profile=netadmin`), `drills/db/` |
| `busybox` (MySQL `slow-log` sidecar) | **1.36** | `tail -n +1 -F /var/log/mysql-slow/slow.log` on the shared `emptyDir` |
| `grafana-community/tempo` (Helm) | **3.2.2** | Tempo **3.1.2** (`tempo_chart_version`). Monolithic chart: StatefulSet `tempo`, 1 replica |
| Frontend image `joindevops/expense-frontend:eks-1.1.0` | `nginx:1.30.8-alpine-otel` | the official image variant that ships `ngx_otel_module`; the image's `nginx.conf` has `load_module modules/ngx_otel_module.so;`. Built from `expense-frontend-v1.1` |
| Backend image `joindevops/expense-backend:eks-1.2.0` | Node.js 24.23.0 (alpine) | built from `expense-backend-v1.2`: `@opentelemetry/sdk-node` 0.302.0, `auto-instrumentations-node` 0.84.1 (http, express, mysql2, pino; others off), `exporter-trace-otlp-grpc` 0.302.0, `api` 1.10.0, prom-client 15.1.3 (OpenMetrics with exemplars), pino 10.4.0. mysql2 instrumentation uses the stable DB semantic conventions: `db.system.name`, `db.query.text`, `db.namespace`. Adds `Server-Timing: app, db, dbwait`, `db_query_duration_seconds`, pool metrics, `db_errors_total{code}`, sqlcommenter, `GET /api/expenses/export` (JSON or CSV, capped at 50,000 rows; drill D12), drill endpoints under `/api/debug/*` behind `ENABLE_DEBUG_ENDPOINTS`. Every `/api/debug/*` route (drill endpoints and the older `ENABLE_DEBUG_API` fault injection) needs `X-Debug-Token` = `DEBUG_TOKEN` (Secret `mysql-credentials`); both switches default to false |
| Backend image `joindevops/expense-backend:eks-1.2.1` | Node.js 24.23.0 (alpine) | built from `expense-backend-v1.2` (version 1.2.1), same dependencies as `eks-1.2.0`. Adds two manual spans (tracer `expense-backend`, `@opentelemetry/api`): `password.hash` on sign-up and `password.verify` on sign-in, children of `request handler - /api/auth/...`, attributes `auth.hash.library=bcryptjs`, `auth.hash.cost` (10) and on verify `auth.result=match\|no_match` (a wrong password is not an error). Still `bcryptjs` (pure JavaScript, one thread: drill D20). The tag in `k8s/expense/app/backend.yaml` must equal this row's (`scripts/check.sh`) |
| k6 (workstation / laptop, `load/journey.js`) | the current release from `dl.k6.io` | README "Load test". Uses only `k6/http`, `k6/metrics` (Trend), `k6/execution`: nothing version specific |

## Service names and ports (from `helm template kps ... -f <rendered kps-values>`)

| Service (namespace `monitoring`) | Port | Pod port | Used in |
| --- | --- | --- | --- |
| `kps-prometheus` | 9090 (`http-web`) | 9090 | TargetGroupBinding `prometheus` (`k8s/platform/targetgroupbindings.yaml`) |
| `kps-alertmanager` | 9093 (`http-web`) | 9093 | TargetGroupBinding `alertmanager` |
| `grafana` | 80 (`http-web`) | 3000 (`grafana`) | TargetGroupBinding `grafana` |
| `blackbox-exporter` | 9115 (`http`) | 9115 | ScrapeConfigs `blackbox-public`/`blackbox-internal` (`k8s/expense/monitoring/scrapeconfigs.yaml.tftpl`) |
| `loki` | 3100 (`http-metrics`), 9095 (`grpc`) | 3100 | Alloy push URL, Grafana Loki datasource, ServiceMonitor `loki`, ruler check in `scripts/check.sh --live` |
| `loki-headless` | 3100 | 3100 | labelled `prometheus.io/service-monitor: "false"`: the ServiceMonitor excludes it (one target, not two) |
| `alloy` | 12345 (`http-metrics`), 4317 (`otlp-grpc`), 4318 (`otlp-http`) | same | ServiceMonitor `alloy` (one target per node), Alloy UI via port-forward; OTLP from nginx and the backend. `internalTrafficPolicy: Local`: a pod reaches the Alloy on its own node only |
| `tempo` | 3200 (`tempo-prom-metrics`: API, query, `/metrics`), 4317 (`grpc-tempo-otlp`) | same | Grafana Tempo datasource `http://tempo.monitoring.svc:3200`, Alloy exporter `tempo.monitoring.svc:4317`, ServiceMonitor `tempo` |

Other names that come from these values: Secret `alertmanager-kps-alertmanager` (rendered root config), Secret
`alertmanager-kps-alertmanager-generated` (what Alertmanager really runs: root config + every AlertmanagerConfig),
StatefulSets `prometheus-kps-prometheus` and `alertmanager-kps-alertmanager`, Grafana datasource uid `prometheus`
(chart default `grafana.sidecar.datasources.uid`, set explicitly), Alertmanager datasource uid `alertmanager`,
Loki `loki`, Tempo `tempo`, CloudWatch `cloudwatch`. Grafana's Deployment and ServiceAccount are both `grafana`
(Pod Identity association `monitoring/grafana` for CloudWatch).

## Template variables (`k8s/**/*.tftpl`, all from `terraform.tfvars`)

| File | Variables |
| --- | --- |
| `k8s/platform/kps-values.yaml.tftpl` | `domain` (Prometheus/Alertmanager `externalUrl`, Grafana `root_url`, dashboard links in Slack), `alert_email_from`, `alert_email_platform`, `region` (CloudWatch datasource) |
| `k8s/expense/monitoring/alertmanagerconfig.yaml.tftpl` | `alert_email_expense`, `alert_email_from`, `domain` (dashboard links in Slack) |
| `k8s/platform/tempo-values.yaml.tftpl` | `bucket` (`terraform/tracing.tf`), `region`, `retention` (`tempo_retention_hours`) |
| `k8s/expense/monitoring/scrapeconfigs.yaml.tftpl` | `domain` (the 3 public blackbox targets) |
| `k8s/platform/loki-values.yaml.tftpl` | `bucket` (S3 bucket, from `terraform/logging.tf`), `region` (`aws_region`), `retention` (`loki_retention_hours`) |

`k8s/platform/alloy/config.alloy` is **not** a template (`file()`, not `templatefile()`): `$1` in it is Alloy's own
syntax. The Alloy chart passes the config through Helm `tpl`, so it must not contain a double opening brace
(`scripts/check.sh` checks it).

Alertmanager templates (`{{ ... }}`) pass through `templatefile()` unchanged; a literal dollar-brace or percent-brace
would have to be doubled (none exist today). Rendered with sample values and checked: valid YAML, `helm template`
of the pinned chart succeeds, `amtool check-config` on the rendered root config succeeds.

## v1.3 values keys (each checked in kube-prometheus-stack 94.5.0)

| Key | Where it lands (checked with `helm template`) |
| --- | --- |
| `defaultRules.rules.kubernetesApps: false` | PrometheusRule `kps-kubernetes-apps` is not rendered (KubePodCrashLooping, KubeContainerWaiting ... gone). Every other default group stays |
| `defaultRules.additionalRuleLabels: {team: platform}` | all 117 rendered default alerts carry `team: platform` |
| `kube-state-metrics.metricLabelsAllowlist: ["namespaces=[team]"]` | KSM arg `--metric-labels-allowlist=namespaces=[team]` → `kube_namespace_labels{label_team}` |
| `prometheus.prometheusSpec.{serviceMonitor,podMonitor,rule,probe,scrapeConfig}NamespaceSelector: {}` | Prometheus CR: every namespace |
| `prometheus.prometheusSpec.enforcedNamespaceLabel: namespace` | Prometheus CR `spec.enforcedNamespaceLabel` |
| `prometheus.prometheusSpec.excludedFromEnforcement` | Prometheus CR. The CRD's `ObjectReference.resource` enum allows `prometheusrules, servicemonitors, podmonitors, probes, scrapeconfigs`; `name` optional (= every object of that kind in the namespace). The chart also prepends its own `kps-*` PrometheusRules on its own (harmless duplicates). **No fallback needed**: the pinned Operator supports it |
| `prometheus.prometheusSpec.persistentVolumeClaimRetentionPolicy`, same under `alertmanager.alertmanagerSpec` | CR `spec.persistentVolumeClaimRetentionPolicy` (`whenDeleted: Delete`: PVCs go on destroy) |
| `alertmanager.alertmanagerSpec.alertmanagerConfigSelector: {matchLabels: {release: kps}}` | Alertmanager CR |
| `alertmanager.alertmanagerSpec.alertmanagerConfigNamespaceSelector: {}` | Alertmanager CR (empty = every namespace; nil would mean only `monitoring`) |
| `alertmanager.alertmanagerSpec.alertmanagerConfigMatcherStrategy: {type: OnNamespace}` | Alertmanager CR (the Operator's default, written out) |

AlertmanagerConfig `monitoring.coreos.com/v1alpha1` (served, storage) in the pinned CRDs: `route.{receiver,
groupBy, groupWait, groupInterval, repeatInterval, routes, matchers[{name, value, matchType}]}`,
`slackConfigs[].{apiURL (SecretKeySelector), channel, sendResolved, title, text}`,
`emailConfigs[].{to, from, smarthost, authUsername, authPassword (SecretKeySelector), sendResolved}`.

Default alerts named in the root incident route: `KubeAPIDown`, `KubeAPIErrorBudgetBurn`, `KubeletDown` exist in
94.5.0; **`CoreDNSDown` does not** (the matcher is kept for charts that ship it; it costs nothing). `NodeNotReady`
and `ClusterWideImpact` are ours (`k8s/platform/rules/pod-health.yaml`).

## ScrapeConfig (blackbox jobs)

kube-prometheus-stack 94.5.0 ships the `ScrapeConfig` CRD as `monitoring.coreos.com/v1alpha1` (served, storage),
with `spec.jobName`, `staticConfigs[].targets/labels`, `metricsPath`, `scrapeInterval`, `relabelings`.
`scrapeConfigSelectorNilUsesHelmValues: true` (chart default, set explicitly), so a ScrapeConfig needs
`release: kps`. v1.3: they live in namespace `expense` (owned by the expense team), so the scrape pool in
Status → Targets is `scrapeConfig/expense/blackbox-public` and every probe series carries `namespace="expense"`.
`jobName` keeps the `job` label `blackbox-public`/`blackbox-internal`.

## Alertmanager file-based secrets

Alertmanager v0.35.1 supports both options used in the root config: `slack_configs[].api_url_file` and
`email_configs[].auth_password_file`. The expense AlertmanagerConfig uses Secret key references instead
(`apiURL`, `authPassword`); the Operator copies those values into the generated config.

## Values keys checked (from v1.2, unchanged)

Every key in `k8s/platform/kps-values.yaml.tftpl` and `k8s/platform/blackbox-values.yaml` exists in the pinned chart's
`values.yaml`, except these, which are commented out there and confirmed in the templates instead:

| Key | Read by |
| --- | --- |
| `grafana.fullnameOverride` | grafana chart `_helpers.tpl` |
| `grafana.sidecar.dashboards.folderAnnotation` | grafana chart `_pod.tpl` |
| `grafana.sidecar.dashboards.provider.foldersFromFilesStructure` | grafana chart `_config.tpl` |
| `fullnameOverride` (blackbox) | blackbox chart `_helpers.tpl` |

## Logs: chart facts (checked with `helm template` of the pinned charts)

Differences from what a reader of older Loki docs would expect:

| Item | Fact in Loki chart 22.0.0 / Alloy chart 1.16.1 |
| --- | --- |
| Mode | `deploymentMode: Monolithic` (old name `SingleBinary`): StatefulSet `loki`, 1 replica; `read`/`write`/`backend` set to 0, gateway, caches, canary and helm test off |
| Storage | `loki.storage.bucketNames.{chunks,ruler}` = our bucket; **no `admin` bucket** (enterprise only); no MinIO; no access keys: the S3 client (aws-sdk-go-v2) uses the default chain, which includes EKS Pod Identity (association `monitoring/loki`) |
| Tenancy | `auth_enabled: false`: one tenant `fake`; rule files land in `/rules/fake` |
| Rules sidecar | `sidecar.rules.searchNamespace` is a **string** (`ALL`), not a list (the schema rejects a list); label `loki_rule: "1"` |
| Auto labels | `discover_service_name: []` and `discover_log_levels: false`: otherwise Loki adds `service_name` / `detected_level` to every stream |
| Volume | `enableStatefulSetAutoDeletePVC: true`, `whenDeleted: Delete` (PVC goes on destroy), `whenScaled: Retain` (drill L7 scales to 0 and back without losing the WAL) |
| Alloy reload | the chart adds the `checksum/config` pod annotation only with `configReloader.enabled: false`: so the reloader is off and a config change rolls the DaemonSet |
| Alloy positions | hostPath `/var/lib/alloy` (`storagePath`), so a restarted Alloy pod continues where it stopped instead of re-reading or skipping lines |
| Alloy level | `stage.regex` takes `[error]`/`[warn]` from the nginx error log; `stage.json` takes `level` from JSON apps (the backend); a line that isn't JSON passes untouched; `stage.drop` (source `level`, value `debug`, reason `debug_level`) drops debug lines |
| Alloy discovery | `discovery.kubernetes` `attach_metadata { namespace = true }` gives `__meta_kubernetes_namespace_label_team`; a pod with several container ports is one file per container (duplicates are read once) |

### Metric names used by the pipeline rules and the Logging pipeline dashboard

| Source | Metrics |
| --- | --- |
| Alloy | `loki_source_file_read_lines_total`, `loki_source_file_files_active_total`, `loki_process_dropped_lines_total{reason}`, `loki_write_sent_bytes_total`, `loki_write_dropped_entries_total{reason}`, `loki_write_batch_retries_total`, `loki_write_request_duration_seconds_count{status_code}`, `prometheus_sd_kubernetes_events_total{role,event}` |
| Loki | `loki_distributor_lines_received_total`, `loki_distributor_bytes_received_total`, `loki_discarded_samples_total{reason,tenant}`, `loki_ingester_memory_streams`, `loki_ingester_memory_chunks`, `loki_ingester_chunks_flushed_total{reason}`, `loki_s3_request_duration_seconds{operation,status_code}` (`status_code` is only `200` or `500`) |

## Retention

Metrics: `retention: 15d`, `retentionSize: 8GB` on a 10Gi gp3 volume. Same edge rule as VM v1.5: no rule or dashboard
uses a range longer than `[15d]`. 30-day SLO, error budget and SLA belong in Mimir.

Logs: `retention_period` = `loki_retention_hours` (168 h = 7 days, whole days between 1 and 30), enforced by the
compactor (`retention_enabled: true`, `delete_request_store: s3`). The bucket's lifecycle rule expires objects after
30 days as a safety net and aborts unfinished multipart uploads.

## Traces: chart facts and metric names (v1.4.0)

Checked with `helm template` of the pinned chart and by running the same binaries locally (backend `eks-1.2.0` code →
Alloy v1.22.1 OTLP → Tempo 3.1.2 → metrics-generator remote write → Prometheus v3.16.0 with the remote-write receiver
and `exemplar-storage`), then stopping Tempo to see the failure metrics.

| Item | Fact |
| --- | --- |
| Tempo 3 config | no `ingester` block any more (Tempo refuses to start with it: `field ingester not found`); recent traces live in the live store, blocks are cut by the block builder and written to S3 |
| Tempo storage | `storage.trace.backend: s3`, bucket + region only, no keys (default AWS chain incl. Pod Identity, association `monitoring/tempo`); WAL on a 10Gi gp3 PVC; retention `backend_worker.compaction.block_retention` = `tempo_retention_hours`; bucket lifecycle deletes after 30 days as a safety net |
| PVC on destroy | the chart has no StatefulSet PVC auto-delete setting; the PVC goes with namespace `monitoring` on destroy |
| Alloy | every `otelcol.*` component used is GA in v1.22.1: `stabilityLevel: generally-available` unchanged |
| Exemplars | backend `/metrics` is served as OpenMetrics (prom-client `openMetricsContentType`); Prometheus `enableFeatures: [exemplar-storage]`, `exemplars.maxSize: 100000`; Tempo's remote write sends exemplars (`send_exemplars: true`) |

| Source | Metric names (as seen) |
| --- | --- |
| Tempo metrics-generator (in Prometheus) | `traces_spanmetrics_calls_total`, `traces_spanmetrics_latency_bucket` / `_sum` / `_count`, `traces_spanmetrics_size_total`; labels `service`, `span_name`, `span_kind` (`SPAN_KIND_SERVER`, `SPAN_KIND_CLIENT`, ...), `status_code` (`STATUS_CODE_UNSET`, `STATUS_CODE_ERROR`, ...), `cluster`. `traces_service_graph_request_total`, `traces_service_graph_request_failed_total`, `traces_service_graph_request_server_seconds_*`, `traces_service_graph_request_client_seconds_*`; labels `client`, `server` |
| Alloy (OTLP pipeline) | `otelcol_receiver_accepted_spans_total`, `otelcol_receiver_refused_spans_total`, `otelcol_exporter_sent_spans_total`, `otelcol_exporter_send_failed_spans_total{error_type, error_permanent}`, `otelcol_exporter_queue_size{data_type="traces"}`; label `component_id="otelcol.exporter.otlp.tempo"` |
| Alloy, Tempo down (seen) | `otelcol_exporter_queue_size` ≥ 1 at once; `send_failed_spans_total{error_type="Unavailable"}` only after the retries give up (~4.5 min: "Exporting failed. Dropping data. no more retries left"). After Tempo is back, Alloy reconnects within its backoff (~30 s) and sends what is still queued; older batches are lost. `AlloyCannotSendSpans` uses both series for that reason |
| Tempo | `tempo_distributor_spans_received_total{tenant}`, `tempo_receiver_accepted_spans`, `tempo_live_store_live_traces`, `tempodb_blocklist_length`, `tempo_block_builder_flush_size_bytes_count`, `tempo_metrics_generator_registry_active_series`, `prometheus_remote_storage_samples_total` / `_failed_total`, `prometheus_remote_storage_exemplars_in_total` (Tempo's own remote write, job `tempo`) |
| Tempo, not seen locally | `tempo_discarded_spans_total{reason,tenant}` (exists in the binary, appears only after a discard), `tempodb_backend_request_duration_seconds` (exists in the binary; the local run used local storage, not S3). **Verify live** |
| Prometheus | `prometheus_tsdb_exemplar_exemplars_in_storage`, `prometheus_tsdb_exemplar_series_with_exemplars_in_storage`, `prometheus_tsdb_exemplar_max_exemplars` |

Series counts. Span metrics + service graph (< 2,000): **verify live** with `count({__name__=~"traces_.*"})`.

MySQL (budget: the collectors added in v1.4.0 < 500), **measured live** on the v1.4.0 cluster with
`count by (c) (label_replace({namespace="expense", job="mysql"}, "c", "$1", "__name__", "mysql_(info_schema_innodb_metrics|info_schema_processlist|perf_schema|global_status|global_variables)_.*"))`:

| Collector | Series | |
| --- | --- | --- |
| `--collect.info_schema.innodb_metrics` | 73 | new in v1.4.0 |
| `--collect.perf_schema.eventsstatements` (top 50 digests) | 57 | new in v1.4.0; grows with the number of digests, at most 50 of them |
| `--collect.info_schema.processlist` (`min_time=1`) | 9 | new in v1.4.0 |
| **new collectors together** | **139** | within the budget (< 500): no flag changes |
| `global_variables` | 471 | exporter default, not part of the budget |
| `global_status` | 466 | exporter default, not part of the budget |

Of the innodb_metrics series only `mysql_info_schema_innodb_metrics_lock_lock_deadlocks_total` is used
(`MySQLDeadlocks`, its panel); MySQL 8 has no deadlock counter in global status.

## Database: mysqld-exporter collectors and metric names (v1.4.0)

Flags checked in the mysqld_exporter v0.21.0 README, added to the exporter's `args` in `k8s/expense/app/mysql.yaml`:

| Flag | Why |
| --- | --- |
| `--collect.perf_schema.eventsstatements`, `.limit=50`, `.digest_text_limit=120` | MySQL's own time per statement digest (the "MySQL" segment, `BackendDBTimeHigh`) |
| `--collect.info_schema.processlist`, `.processlist.min_time=1` | long-running queries by command/state (`MySQLLongRunningQuery`) |
| `--collect.info_schema.innodb_metrics` | deadlocks and other InnoDB counters |

| What | Metric |
| --- | --- |
| global status (generic rule: lowercase name) | `mysql_global_status_threads_connected`, `_threads_running`, `_aborted_connects`, `_aborted_clients`, `_slow_queries`, `_innodb_row_lock_waits`, `_innodb_row_lock_time` (**milliseconds**), `_innodb_buffer_pool_reads`, `_innodb_buffer_pool_read_requests`, `_table_locks_waited`, `_uptime` |
| labelled global status | `mysql_global_status_connection_errors_total{error}` (`max_connections` = refused), `mysql_global_status_commands_total{command}` |
| variables | `mysql_global_variables_max_connections` |
| InnoDB metrics | `mysql_info_schema_innodb_metrics_<subsystem>_<name>_total`, e.g. deadlocks = `mysql_info_schema_innodb_metrics_lock_lock_deadlocks_total` |
| processlist | `mysql_info_schema_processlist_threads{command,state}`, `mysql_info_schema_processlist_seconds{command,state}` (the **sum** of the threads' times; values lowercased, spaces → `_`, e.g. `command="query"`) |
| performance_schema | `mysql_perf_schema_events_statements_total`, `_seconds_total`, `_rows_examined_total`, ... `{schema, digest, digest_text}` |

The sqlcommenter comment (`/*traceparent='00-…'*/`) is stripped by MySQL's digest normalisation, so the digest count
does not grow with traffic. **Verify live** (C9).

## Backend DB metrics: which ones are used (v1.4.0)

The new dashboards (Expense / Request journey, Expense / MySQL) and the alerts (`BackendDBTimeHigh`,
`DBNetworkGapHigh`, `BackendDBPool*`, `BackendDBErrors`, the `backend:db_pool_*` recording rules) use only the
eks-1.2.0 metrics: `db_query_duration_seconds` (after the connection is acquired: network + MySQL),
`db_pool_acquire_seconds` (pool wait), `db_pool_connections`, `db_pool_waiting_requests`, `db_pool_size`,
`db_errors_total{code}`. The older `expense_db_query_duration_seconds` (pool wait **included**),
`expense_db_query_errors_total` and `expense_db_pool_*` are still exported, unchanged since eks-1.0.0, only so that
nothing that already reads them breaks. No dashboard or rule in this repo, or in the v1.x infra repos before it,
reads them; don't build new panels on them.

## Alertmanager inhibition test (`scripts/check.sh`)

The workstation's Alertmanager release archive (v0.35.1, the same as kps) contains `amtool` **and** `alertmanager`;
the userdata keeps both in `/opt/alertmanager`. `check.sh` starts `alertmanager` on 127.0.0.1:19093 with the merged
config for a few seconds, posts alerts through the v2 API and reads `status.inhibitedBy` (nothing is delivered:
`group_wait`, 10s, is longer than the ~3 s test). Checked locally with Alertmanager 0.35.1: 8 of 8 cases pass.

## Resource requests budget (changes-05, mysql-0 at 768Mi)

What the scheduler reserves: every pod's **requests** (limits don't count). Repo values from `helm template` of the
pinned charts with the repo's values (2026-12-16); the EKS add-ons are not in this repo: their defaults, approximate.
Sidecars without requests (Grafana's two, Loki's rules sidecar, the operator's config-reloader) count 0.

| Group | Pods | CPU | Memory |
| --- | --- | --- | --- |
| expense | backend ×2 (100m/128Mi), frontend ×2 (nginx 50m/64Mi + exporter 10m/16Mi), mysql-0 (mysql 250m/768Mi + exporter 10m/16Mi + slow-log 5m/8Mi) | 585m | 1208Mi |
| monitoring | Prometheus 200m/512Mi, Alertmanager 50m/64Mi, Grafana 100m/256Mi, operator 50m/64Mi, kube-state-metrics 20m/64Mi, blackbox 10m/32Mi, Loki 100m/512Mi, Tempo 100m/512Mi | 630m | 2016Mi |
| kube-system (repo) | aws-load-balancer-controller (no requests), metrics-server 100m/200Mi | 100m | 200Mi |
| kube-system (EKS add-ons, approx.) | CoreDNS ×2 (100m/70Mi), EBS CSI controller ×2 (~60m/240Mi) | 320m | 620Mi |
| per node (DaemonSets) | Alloy 50m/128Mi, node-exporter 20m/32Mi; add-ons: aws-node ~25m, kube-proxy ~100m, ebs-csi-node ~30m/120Mi, pod identity agent ~0 | 225m | 280Mi |
| **total, 2 nodes** | | **2085m** | **4604Mi** |

Allocatable per `t3.medium` (AL2023): ~1930m CPU and ~3.4 GiB (~3480Mi) memory, 2 vCPU / 4 GiB minus kube-reserved
and the eviction threshold. Confirm on a node: `kubectl describe node | grep -A6 Allocatable` (with `maxPods: 110`
check that kube-reserved memory is the default's, not sized for 110 pods).

| Rule (changes-05) | 2 × t3.medium | Result |
| --- | --- | --- |
| total requests ≤ 80 % of all nodes' allocatable | memory 4604 / 6960Mi = 66 %, CPU 2085 / 3860m = 54 % | pass |
| the largest pod fits on one node | mysql-0 792Mi (Prometheus 512Mi) vs ~3200Mi free after the DaemonSets | pass |
| (not required) requests survive one node loss | 4604Mi > one node's 3480Mi | no: kps's `KubeMemoryOvercommit` fires, and in drill 15 some pods stay Pending until the replacement node joins |

Decision: `node_count` stays **2**. Three nodes (+USD 0.042/h On-Demand) would bring the one-node-loss case to
~70 % (4884 / 6960Mi) and silence `KubeMemoryOvercommit`; set `node_count = 3` in terraform.tfvars for that.

## AIOps agent (v1.5.0, checked 2026-12-17)

| Item | Version / fact | Checked how |
| --- | --- | --- |
| Agent image | `joindevops/expense-aiops-agent:1.0.0`, base `python:3.13-slim`, UID 10001 | `agent/Dockerfile` |
| `anthropic[bedrock]` | **2.22.0** (exact pin). 2.x sends API version `2026-10-21`, which Claude in Amazon Bedrock accepts for Claude 4.7 and later, Sonnet 5.5 included | installed; `AnthropicBedrockMantle` / `AsyncAnthropicBedrockMantle`, `BetaRefusalFallbackMiddleware`, `BetaFallbackState` exist; a local fake `bedrock-mantle` endpoint received a SigV4-signed request with `anthropic-version: 2026-10-21`, `thinking: {type: adaptive}`, `output_config.effort`, strict tools, and the JSON-schema `output_config.format` on the final call |
| Bedrock model | `global.anthropic.claude-sonnet-5-5` (Global cross-region inference profile, endpoint `bedrock-runtime.us-east-1.amazonaws.com`, SDK client `AsyncAnthropicBedrock`); refusal fallback optional. `bedrock_api = "mantle"` keeps the `bedrock-mantle` route for models with In-Region routing | tested 2026-12-21 in account 160885265516: mantle 404 for Sonnet 5.5, runtime OK |
| Global endpoint | On `bedrock-runtime`: the `global.` inference-profile ID. On `bedrock-mantle`: not documented, and no prefix worked in the test | Claude docs 2026-12-17; test 2026-12-21 |
| IAM for inference (runtime) | `bedrock:InvokeModel`, `bedrock:InvokeModelWithResponseStream` on the inference profile ARN, and on the foundation-model ARNs (`arn:aws:bedrock:*::…` and the global form `arn:aws:bedrock:::…`) with condition `bedrock:InferenceProfileArn` | AWS Bedrock docs, cross-region inference IAM |
| IAM for inference (mantle) | action `bedrock-mantle:CreateInference` (access level Write), resource type **`project`** `arn:${Partition}:bedrock-mantle:${Region}:${Account}:project/${ResourceId}`, condition keys `aws:ResourceTag/${TagKey}`, **`bedrock-mantle:Model`**, `bedrock-mantle:ServiceTier`. `bedrock-mantle:CallWithBearerToken` is a separate permission for API keys: **not granted**. The Claude docs' wording "only on the allowed model ARNs" does not match the reference (there is no model resource type); the policy uses the `bedrock-mantle:Model` condition instead | AWS Service Authorization Reference, "Amazon Bedrock Powered by AWS Mantle" (`list_bedrock-mantle.html`) |
| Bedrock features used | prompt caching (explicit `cache_control` on the last tool and the system prompt), thinking, structured outputs: listed as supported on Claude in Amazon Bedrock. Server-side `fallbacks`: **not** supported (client-side middleware instead) | Claude docs "Claude in Amazon Bedrock", Feature support |
| Sonnet 5.5 model access | not on Bedrock's open list ("check Amazon Bedrock model access in the AWS console") | Claude docs, Access |
| FastAPI / uvicorn | 0.168.2 / 0.58.0 | pip, 2026-12-17 |
| httpx | 0.29.0 (agent's own calls; the Anthropic SDK uses its own `httpx2`) | pip |
| boto3 | 1.45.2 (CloudWatch, ELBv2; Pod Identity through the default credential chain) | pip |
| prometheus-client / pydantic-settings / jsonschema | 0.27.0 / 2.16.4 / 4.25.1 | pip |
| Kubernetes access | plain REST over httpx with the ServiceAccount token (no `kubernetes` client library) | `tools/kubernetes.py` |
| Slack | incoming webhook, plain HTTPS POST (no `slack_sdk`) | `sinks/slack.py` |
| Terraform providers | `grafana/grafana` 5.3.0 (`~> 5.3`), `hashicorp/random` 3.9.1 (`~> 3.9`) | registry.terraform.io, `terraform init` |
| VPC CNI | add-on configuration `enableNetworkPolicy = "true"` | EKS vpc-cni add-on configuration schema |
| Agent metrics | `aiops_alerts_received_total{status}`, `aiops_incidents_total{state}`, `aiops_active_incidents`, `aiops_investigation_duration_seconds`, `aiops_investigations_total{result}`, `aiops_tool_calls_total{tool,result}`, `aiops_bedrock_tokens_total{model,type}`, `aiops_bedrock_refusals_total{category}`, `aiops_slack_errors_total`, `aiops_github_errors_total`, `aiops_daily_budget_exhausted`, `aiops_bedrock_ready` | `agent/src/aiops_agent/metrics.py` |
