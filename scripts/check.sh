#!/usr/bin/env bash
# Static checks of the monitoring config. Run on the workstation (Linux), from anywhere in the repo.
#
#   scripts/check.sh          no cluster needed (internet only, to fetch the charts):
#                               1. rules       promtool check rules + promtool test rules (the six PrometheusRules)
#                               2. kps         helm template with the rendered values (sample domain/e-mails)
#                               3. alertmanager amtool check-config on the root config from that render
#                               4. routes      the six README route tests, against the root config with the
#                                              expense AlertmanagerConfig merged in the way the Operator does;
#                                              inhibition: a throw-away local Alertmanager on that config gets
#                                              test alerts and must report the right ones as inhibited
#                               5. logs        Loki + Alloy helm template, alloy fmt/validate of config.alloy,
#                                              LogQL rules (lokitool lint/check, team + namespace labels),
#                                              nginx -t of the frontend's default.conf with the image's nginx
#                                              (eks-1.1.0: nginx + ngx_otel_module)
#                               6. dashboards  every query parses: PromQL with promtool, LogQL with lokitool
#                               7. traces      Tempo helm template with the rendered values (S3, Pod Identity,
#                                              retention, metrics-generator -> Prometheus)
#                               8. load, drills k6 inspect of load/journey.js per scenario (if k6 is installed),
#                                              sign-ups in setup(), the drill files
#                               9. aiops       (v1.5.0) the AIOps agent: manifests parse, RBAC verbs are
#                                              get/list/watch only, agent unit tests (python >= 3.11)
#   scripts/check.sh --live   the six route tests and the inhibition test against the config Alertmanager
#                             really runs (Secret alertmanager-kps-alertmanager-generated), the Loki
#                             ruler has loaded the expense log rules (one fetch, port-forward to
#                             svc/loki), Tempo has no expense-frontend traces for /api/health/ in the
#                             last 5 min (port-forward to svc/tempo), one throw-away sign-up through the
#                             ALB shows up in Tempo as a password.hash span, Grafana's Loki datasource
#                             has a working trace link (url ${__value.raw}) on every derived field,
#                             nginx logs a trace_id only for requests it traced (/ and /api/health/
#                             lines have "", an /api/expenses id opens in Tempo)
#                             (port-forward to svc/grafana, admin login from Secret grafana-admin, not
#                             printed), and the backend's debug
#                             routes are a 404 from nginx through the ALB in any letter case; needs
#                             kubectl access and DOMAIN (/etc/profile.d/expense.sh on the workstation);
#                             (v1.5.0) the AIOps agent is ready and read-only (scripts/check-aiops-rbac.sh
#                             --k8s-only; the IAM half needs the laptop's admin credentials)
#
# Needs promtool, amtool, lokitool, alloy, yq, jq, helm, curl, k6 (the workstation userdata installs them);
# kubectl for --live. The inhibition test runs the alertmanager binary that comes with amtool
# (/opt/alertmanager/alertmanager on the workstation) on 127.0.0.1:19093 for a few seconds.
# nginx -t runs the frontend image with docker or podman if there is one
# (laptop), otherwise as a short-lived pod in namespace default (workstation: needs the cluster).
# Exit code 0 only if every check passed; every failed check is listed at the end.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 2   # repo root

MODE="${1:-offline}"
case "$MODE" in
  offline | --live) ;;
  *) echo "usage: scripts/check.sh [--live]" >&2; exit 2 ;;
esac

WORK="$(mktemp -d)"
PF_PIDS=() # --live: background kubectl port-forwards, stopped on exit
cleanup() {
  [ "${#PF_PIDS[@]}" -eq 0 ] || kill "${PF_PIDS[@]}" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM # the EXIT trap still runs

FAILED=()
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; FAILED+=("$1"); }
# check <name> <command...>: runs it, shows its output only if it fails.
check() {
  local name="$1" out
  shift
  if out="$("$@" 2>&1)"; then pass "$name"; else printf '%s\n' "$out" | sed 's/^/      /'; fail "$name"; fi
}
section() { printf '\n==> %s\n' "$*"; }

need="amtool yq jq curl"
[ "$MODE" = offline ] && need="$need promtool helm lokitool alloy"
[ "$MODE" = --live ] && need="$need kubectl"
for t in $need; do
  command -v "$t" >/dev/null || { echo "missing tool: $t (installed by the workstation userdata)" >&2; exit 2; }
done

# ---- The six route tests (README, "Verify the routing"). expected|labels --------
# "null" in a result means: stop, send nothing more. expense-slack,null = expense only.
# v1.5.0: every alert except Watchdog/InfoInhibitor also reaches aiops-agent (first root route, continue: true).
ROUTE_TESTS='expense/expense-alerting/expense-slack,aiops-agent,null|alertname=PodCrashLooping namespace=expense team=expense severity=warning
expense/expense-alerting/expense-critical,aiops-agent,null|alertname=BackendDown namespace=expense team=expense severity=critical
aiops-agent,platform|alertname=PodCrashLooping namespace=sandbox-a severity=warning
aiops-agent,platform-incident|alertname=ClusterWideImpact team=platform severity=critical
aiops-agent,platform-incident|alertname=NodeNotReady team=platform severity=critical node=x
expense/expense-alerting/expense-slack,aiops-agent,platform|alertname=KubePersistentVolumeFillingUp team=platform namespace=expense severity=warning
null|alertname=Watchdog severity=none
aiops-agent,platform|alertname=AIOpsAgentDown team=platform namespace=monitoring severity=warning'

# route_tests <alertmanager config file> <label for the output>
route_tests() {
  local cfg="$1" tag="$2" expected labels got
  while IFS='|' read -r expected labels; do
    # shellcheck disable=SC2086 # labels are separate arguments on purpose
    got="$(amtool config routes test --config.file="$cfg" $labels 2>&1 | tr -d '\r')"
    if [ "$got" = "$expected" ]; then
      pass "$tag: $labels -> $got"
    else
      echo "      expected: $expected"
      echo "      got:      $got"
      fail "$tag: $labels"
    fi
  done <<<"$ROUTE_TESTS"
}

# ---- Inhibition (alertmanagerconfig.yaml.tftpl, inhibitRules) ------------------------
# One scenario: two causes fire (MySQLDown, MySQLConnectionsRefused) with their effects, plus alerts
# that must NOT be muted (another namespace, an unrelated alert). expected|labels; expected = inhibited
# or active. A local Alertmanager evaluates the real config: nothing is sent (no receiver is reached
# within the ~3 seconds it runs; group_wait is 10s).
INHIBIT_TESTS='active|alertname=MySQLDown namespace=expense team=expense severity=critical
active|alertname=MySQLConnectionsRefused namespace=expense team=expense severity=critical
inhibited|alertname=BackendDBErrors namespace=expense team=expense severity=warning code=ER_CON_COUNT_ERROR
inhibited|alertname=BackendCannotReachMySQL namespace=expense team=expense severity=critical
inhibited|alertname=PodNotReady namespace=expense team=expense severity=warning pod=backend-1
inhibited|alertname=MySQLConnectionsNearLimit namespace=expense team=expense severity=warning
active|alertname=PodNotReady namespace=sandbox-a severity=warning pod=web-1
active|alertname=MySQLSlowQueriesHigh namespace=expense team=expense severity=warning'

# inhibit_tests <alertmanager config file> <label for the output>
inhibit_tests() {
  local cfg="$1" tag="$2" am pid json expected labels got i
  am="$(command -v alertmanager || echo /opt/alertmanager/alertmanager)"
  if [ ! -x "$am" ]; then fail "$tag: alertmanager binary not found (comes with amtool: /opt/alertmanager)"; return; fi
  mkdir -p "$WORK/am-data-$tag"
  "$am" --config.file="$cfg" --storage.path="$WORK/am-data-$tag" --web.listen-address=127.0.0.1:19093 \
    --cluster.listen-address= >"$WORK/am-$tag.log" 2>&1 &
  pid=$!
  for i in $(seq 1 20); do curl -fs http://127.0.0.1:19093/-/ready >/dev/null 2>&1 && break; sleep 0.5; done
  # all test alerts in one POST (labels "a=b c=d" -> JSON objects)
  json="$(while IFS='|' read -r expected labels; do
      printf '%s\n' "$labels" | tr ' ' '\n' | jq -R 'split("=") | {(.[0]): .[1]}' | jq -s '{labels: add}'
    done <<<"$INHIBIT_TESTS" | jq -s .)"
  if ! curl -fs -XPOST -H 'Content-Type: application/json' -d "$json" http://127.0.0.1:19093/api/v2/alerts >/dev/null; then
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    sed 's/^/      /' "$WORK/am-$tag.log" | tail -n 5
    fail "$tag: local Alertmanager did not accept the test alerts"
    return
  fi
  sleep 2
  curl -fs http://127.0.0.1:19093/api/v2/alerts >"$WORK/am-alerts-$tag.json"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  while IFS='|' read -r expected labels; do
    export LABELS_JSON="$(printf '%s\n' "$labels" | tr ' ' '\n' | jq -R 'split("=") | {(.[0]): .[1]}' | jq -s -c add)"
    got="$(jq -r '(env.LABELS_JSON | fromjson) as $l | .[] | select(.labels == $l) | if (.status.inhibitedBy | length) > 0 then "inhibited" else "active" end' "$WORK/am-alerts-$tag.json")"
    if [ "$got" = "$expected" ]; then
      pass "$tag: $labels -> $got"
    else
      echo "      expected: $expected"
      echo "      got:      ${got:-<alert not found>}"
      fail "$tag: $labels"
    fi
  done <<<"$INHIBIT_TESTS"
}

summary() {
  echo
  if [ "${#FAILED[@]}" -eq 0 ]; then
    echo "ALL CHECKS PASSED"
    exit 0
  fi
  echo "FAILED CHECKS (${#FAILED[@]}):"
  printf '  - %s\n' "${FAILED[@]}"
  exit 1
}

# port_forward <service> <local port> <service port>: kubectl port-forward to a monitoring Service in
# the background (stopped by the EXIT trap); returns once the local port answers, at most 10 s.
port_forward() {
  local pid
  kubectl -n monitoring port-forward "svc/$1" "$2:$3" >/dev/null 2>&1 &
  pid=$!
  PF_PIDS+=("$pid")
  for _ in $(seq 1 20); do
    curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$2/" && return 0
    kill -0 "$pid" 2>/dev/null || return 1 # port-forward gave up
    sleep 0.5
  done
  return 1
}

# tempo_health_traces <tempo url>: 0 traces of expense-frontend for /api/health* in the last 5 min.
tempo_health_traces() {
  local t="$1" now id keys key k n
  now=$(date +%s)
  id=$(curl -s --max-time 10 -G "$t/api/search" \
    --data-urlencode 'q={ resource.service.name = "expense-frontend" && kind = server }' \
    --data-urlencode limit=1 --data-urlencode "start=$((now - 3600))" --data-urlencode "end=$now" |
    jq -r '.traces[0].traceID // empty')
  [ -n "$id" ] || { echo "no expense-frontend trace in the last hour: send traffic first (k6 run -e DOMAIN=\$DOMAIN load/journey.js)"; return 1; }
  # Every attribute key of the expense-frontend spans whose value is an /api/ path (Tempo returns
  # OTLP JSON: .batches, or .trace.resourceSpans from /api/v2).
  keys=$(curl -s --max-time 10 "$t/api/traces/$id" | jq -r '
    [(.batches // .trace.resourceSpans // .resourceSpans // [])[]
      | select(any(.resource.attributes[]?; .key == "service.name" and .value.stringValue == "expense-frontend"))
      | (.scopeSpans // .instrumentationLibrarySpans // [])[].spans[].attributes[]?
      | select((.value.stringValue // "") | test("^(https?://[^/]+)?/api/")) | .key] | unique | .[]')
  key=""
  for k in http.target url.path http.route; do
    grep -qx "$k" <<<"$keys" && { key="$k"; break; }
  done
  [ -n "$key" ] || key=$(head -n1 <<<"$keys")
  [ -n "$key" ] || { echo "trace $id: no attribute with an /api/ path on the expense-frontend span"; return 1; }
  echo "path attribute on the nginx span (from trace $id): span.$key"
  n=$(curl -s --max-time 10 -G "$t/api/search" \
    --data-urlencode "q={ resource.service.name = \"expense-frontend\" && span.$key =~ \".*/api/health.*\" }" \
    --data-urlencode limit=100 --data-urlencode "start=$((now - 300))" --data-urlencode "end=$now" |
    jq 'if type == "object" and has("metrics") then (.traces // [] | length) else empty end')
  echo "expense-frontend traces with span.$key ~ /api/health in the last 5 min: ${n:-no answer}"
  [ "$n" = 0 ]
}

# signup_traced <tempo url> <domain>: one sign-up through the ALB as a throw-away user
# check-<random>@lab.local (nothing is deleted: it is one more row in users), then Tempo must have
# a password.hash span of expense-backend in the last 5 min (backend image eks-1.2.1). Spans reach
# Tempo through Alloy's batch in a few seconds: up to 30 s of retries.
signup_traced() {
  local t="$1" domain="$2" user code now n i
  user="check-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -H 'Content-Type: application/json' \
    -d "{\"email\":\"$user@lab.local\",\"password\":\"$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')\",\"displayName\":\"$user\"}" \
    "https://expense.$domain/api/auth/signup")
  echo "POST /api/auth/signup as $user@lab.local: HTTP $code"
  [ "$code" = 201 ] || return 1
  for i in $(seq 1 10); do
    now=$(date +%s)
    n=$(curl -s --max-time 10 -G "$t/api/search" \
      --data-urlencode 'q={ resource.service.name = "expense-backend" && name = "password.hash" }' \
      --data-urlencode limit=20 --data-urlencode "start=$((now - 300))" --data-urlencode "end=$now" |
      jq '.traces // [] | length')
    [ "${n:-0}" -gt 0 ] 2>/dev/null && { echo "traces with a password.hash span in the last 5 min: $n (after $((i * 3)) s)"; return 0; }
    sleep 3
  done
  echo "no password.hash span in Tempo after 30 s: is the backend image eks-1.2.1? (kubectl -n expense get deploy backend -o wide)"
  return 1
}

# nginx_trace_ids <loki url> <tempo url> <domain>: / and /api/health/ through the ALB, once each with a
# random query string; their nginx lines in Loki must have trace_id "" (not traced, so no id: a link
# would say "trace not found"). A recent nginx line for /api/expenses must have a 32-hex trace_id that
# Tempo returns. Lines reach Loki through Alloy in seconds: up to 30 s of retries.
nginx_trace_ids() {
  local l="$1" t="$2" domain="$3" tag now i lines static health id code
  tag="check-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
  curl -s -o /dev/null --max-time 15 "https://expense.$domain/?$tag"
  curl -s -o /dev/null --max-time 15 "https://expense.$domain/api/health/ready?$tag"
  for i in $(seq 1 10); do
    now=$(date +%s)
    lines=$(curl -s --max-time 10 -G "$l/loki/api/v1/query_range" \
      --data-urlencode "query={namespace=\"expense\", container=\"frontend\"} |= \"$tag\" | json" \
      --data-urlencode "start=$((now - 300))000000000" --data-urlencode "end=${now}000000000" --data-urlencode limit=20 |
      jq -r '.data.result[]?.values[]?[1]' | tr -d '\r')
    static=$(jq -r 'select(.uri | startswith("/?")) | "[" + .trace_id + "]"' <<<"$lines" 2>/dev/null | head -n1)
    health=$(jq -r 'select(.uri | startswith("/api/health/")) | "[" + .trace_id + "]"' <<<"$lines" 2>/dev/null | head -n1)
    [ -n "$static" ] && [ -n "$health" ] && break
    sleep 3
  done
  echo "nginx line for /?$tag: trace_id ${static:-(no line)}; for /api/health/ready?$tag: trace_id ${health:-(no line)}"
  [ "$static" = "[]" ] && [ "$health" = "[]" ] || return 1
  now=$(date +%s)
  id=$(curl -s --max-time 10 -G "$l/loki/api/v1/query_range" \
    --data-urlencode 'query={namespace="expense", container="frontend"} | json | uri =~ "/api/expenses.*" and trace_id != ""' \
    --data-urlencode "start=$((now - 900))000000000" --data-urlencode "end=${now}000000000" --data-urlencode limit=1 |
    jq -r '.data.result[0].values[0][1] // empty' | tr -d '\r' | jq -r '.trace_id // empty' 2>/dev/null)
  [[ "$id" =~ ^[0-9a-f]{32}$ ]] || { echo "no nginx /api/expenses line with a trace_id in the last 15 min: send traffic first (k6 run -e DOMAIN=\$DOMAIN load/journey.js)"; return 1; }
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$t/api/traces/$id")
  echo "nginx /api/expenses line: trace_id $id -> Tempo HTTP $code"
  [ "$code" = 200 ]
}

# grafana_trace_links <grafana url>: every derived field of the Loki datasource, as Grafana really has
# it (GET /api/datasources/uid/loki), links to the trace with url ${__value.raw}. An empty url means
# a $ escape went missing (kps-values.yaml.tftpl): "View trace" then opens an empty Tempo query.
# The admin login is read from Secret grafana-admin and given to curl on stdin as a header (-H @-): it is not in
# the process list and not printed.
grafana_trace_links() {
  local g="$1" u p
  u=$(kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-user}' | base64 -d) &&
    p=$(kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d) &&
    [ -n "$u" ] && [ -n "$p" ] || { echo "cannot read Secret grafana-admin (monitoring)"; return 1; }
  printf 'Authorization: Basic %s\n' "$(printf '%s:%s' "$u" "$p" | base64 | tr -d '\n')" |
    curl -s --max-time 10 -H @- "$g/api/datasources/uid/loki" >"$WORK/loki-ds.json"
  unset u p
  jq -r '.jsonData.derivedFields[]? | "\(.name): url \(.url | tojson)"' "$WORK/loki-ds.json" 2>/dev/null ||
    { echo "no datasource JSON from Grafana: $(head -c 200 "$WORK/loki-ds.json")"; return 1; }
  jq -e '(.jsonData.derivedFields | length) > 0 and
    all(.jsonData.derivedFields[]; .url == "${__value.raw}")' "$WORK/loki-ds.json" >/dev/null
}

# ================================================================== --live
if [ "$MODE" = --live ]; then
  section "routes: the generated config in the cluster"
  if kubectl -n monitoring get secret alertmanager-kps-alertmanager-generated \
    -o jsonpath='{.data.alertmanager\.yaml\.gz}' | base64 -d | gunzip >"$WORK/am-live.yaml" 2>/dev/null &&
    [ -s "$WORK/am-live.yaml" ]; then
    pass "read Secret alertmanager-kps-alertmanager-generated"
    echo "      route order (top level): $(yq -o=json -I=0 '[.route.routes[] | .receiver + (select(.continue == true) | " (continue)" // "")]' "$WORK/am-live.yaml")"
    route_tests "$WORK/am-live.yaml" "live route"
    inhibit_tests "$WORK/am-live.yaml" "live inhibit"
  else
    fail "read Secret alertmanager-kps-alertmanager-generated (kubectl access? kps installed?)"
  fi

  section "aiops: the AIOps agent is ready and read-only (v1.5.0)"
  check "aiops: deployment aiops-agent is available" \
    kubectl -n monitoring wait --for=condition=Available deployment/aiops-agent --timeout=60s
  check "aiops: /readyz (SQLite + Bedrock self-test)" bash -c '
    kubectl -n monitoring exec deploy/aiops-agent -- python -c "import urllib.request as u; print(u.urlopen(\"http://127.0.0.1:8080/readyz\").read().decode())"'
  check "aiops: RBAC is read-only (scripts/check-aiops-rbac.sh --k8s-only)" scripts/check-aiops-rbac.sh --k8s-only

  section "logs: the Loki ruler (tenant fake) has the expense rules"
  # The rules are fetched ONCE, through a port-forward: through the API server's service proxy
  # (kubectl get --raw .../services/loki:3100/proxy/...) each call took tens of seconds and had no
  # timeout. The proxy stays as the fallback if the port-forward doesn't come up, with a timeout.
  RULES="$WORK/loki-rules.json"
  if port_forward loki 13100 3100; then
    curl -s --max-time 10 http://127.0.0.1:13100/prometheus/api/v1/rules >"$RULES"
  fi
  if ! jq -e .data "$RULES" >/dev/null 2>&1; then
    echo "      (port-forward to svc/loki failed: asking through the API server proxy instead)"
    timeout 30 kubectl get --raw "/api/v1/namespaces/monitoring/services/loki:3100/proxy/prometheus/api/v1/rules" >"$RULES" 2>/dev/null
  fi
  check "live: Loki ruler lists group expense_logs (BackendErrorLogsHigh, BackendCannotReachMySQL, FrontendServing5xx)" \
    jq -e '[.data.groups[] | select(.name == "expense_logs") | .rules[].name] | sort == ["BackendCannotReachMySQL", "BackendErrorLogsHigh", "FrontendServing5xx"]' "$RULES"
  check "live: Loki ruler lists group expense_mysql_logs (MySQLAccessDeniedLogged, MySQLDeadlockLogged, MySQLSlowQueryLogged)" \
    jq -e '[.data.groups[] | select(.name == "expense_mysql_logs") | .rules[].name] | sort == ["MySQLAccessDeniedLogged", "MySQLDeadlockLogged", "MySQLSlowQueryLogged"]' "$RULES"

  section "traces: the health probes make no frontend traces"
  # nginx: location /api/health/ has otel_trace off (frontend.yaml), so the blackbox probe app_ready
  # (through the ALB) makes no trace. The path attribute is the one nginx's otel module really sets:
  # read from a recent expense-frontend trace (the first attribute whose value is an /api/ path,
  # http.target / url.path / http.route preferred), not assumed.
  if port_forward tempo 13200 3200; then
    check "live: no expense-frontend traces for /api/health/ in the last 5 min (TraceQL on Tempo)" tempo_health_traces http://127.0.0.1:13200
    # eks-1.2.1: bcrypt has its own span (password.hash), not a gap inside the request handler.
    if [ -n "${DOMAIN:-}" ]; then
      check "live: a sign-up through the ALB -> password.hash span of expense-backend in Tempo (eks-1.2.1)" signup_traced http://127.0.0.1:13200 "$DOMAIN"
    else
      fail "live: password.hash in Tempo: DOMAIN is not set (source /etc/profile.d/expense.sh)"
    fi
    # nginx logs a trace_id only for requests it traced (frontend.yaml, $traced): Loki port-forward
    # from the logs section above (127.0.0.1:13100).
    if [ -n "${DOMAIN:-}" ] && curl -s -o /dev/null --max-time 2 http://127.0.0.1:13100/ready; then
      check "live: nginx lines: / and /api/health/ have trace_id \"\", an /api/expenses trace_id opens in Tempo" nginx_trace_ids http://127.0.0.1:13100 http://127.0.0.1:13200 "$DOMAIN"
    else
      fail "live: nginx trace_id lines: needs DOMAIN and the Loki port-forward (127.0.0.1:13100)"
    fi
  else
    fail "live: port-forward to svc/tempo (monitoring) on 127.0.0.1:13200"
  fi

  section "grafana: Loki log line -> trace links (derived fields)"
  if port_forward grafana 13000 80; then
    check "live: Grafana Loki datasource: every derived field url is \${__value.raw} (View trace opens the trace)" grafana_trace_links http://127.0.0.1:13000
  else
    fail "live: port-forward to svc/grafana (monitoring) on 127.0.0.1:13000"
  fi

  section "workstation: k6 (load/journey.js, drills D12 and D20)"
  # Installed by the workstation userdata (dnf, dl.k6.io); its ws-check also runs k6 version.
  check "live: k6 is installed (k6 version)" k6 version

  section "app: /api/debug/ is blocked at nginx, through the ALB, in any letter case"
  # nginx's own 404 is an HTML page; a 404 from the backend would be JSON. Each must be nginx's.
  # Express matches routes in any letter case, so a case-sensitive nginx block would let
  # /api/Debug/... through (frontend.yaml: location ~* ^/api/debug(/|$)).
  if [ -z "${DOMAIN:-}" ]; then
    fail "live: DOMAIN is not set (source /etc/profile.d/expense.sh, or export DOMAIN=<domain_name>)"
  else
    for p in /api/debug/x /api/Debug/x /API/DEBUG/X /api/debug/error /api/Debug/error /api/debug; do
      check "live: https://expense.$DOMAIN$p -> 404 from nginx" bash -c '
        out=$(curl -s -o /dev/null -w "%{http_code} %{content_type}" --max-time 15 "https://expense.$1$2")
        echo "got: $out"
        case "$out" in "404 text/html"*) exit 0 ;; *) exit 1 ;; esac' _ "$DOMAIN" "$p"
    done
    # Control: a normal API route goes through (401 from the backend: no session), so the 404s
    # above are nginx's block and not a broken path.
    check "live: https://expense.$DOMAIN/api/expenses/export -> 401 from the backend (route reachable)" bash -c '
      out=$(curl -s -o /dev/null -w "%{http_code} %{content_type}" --max-time 15 "https://expense.$1/api/expenses/export")
      echo "got: $out"
      case "$out" in "401 application/json"*) exit 0 ;; *) exit 1 ;; esac' _ "$DOMAIN"
  fi
  summary
fi

# ================================================================== offline
# Sample values for the .tftpl files (Terraform fills in the real ones from terraform.tfvars).
SAMPLE_DOMAIN="example.com"
SAMPLE_FROM="lab.sender@gmail.com"
SAMPLE_PLATFORM="platform-team@example.com"
SAMPLE_EXPENSE="expense-team@example.com"
SAMPLE_BUCKET="expense-loki-123456789012-us-east-1"
SAMPLE_REGION="us-east-1"
SAMPLE_RETENTION="168"

# render <file.tftpl> <out>: what templatefile() does for our variables. Fails on any other
# ${...}; afterwards undoes Terraform's escapes ($${ -> ${, %%{ -> %{).
render() {
  sed -e '/^%{ if aiops_enabled ~}$/d' -e '/^%{ endif ~}$/d' \
    -e "s/\${domain}/$SAMPLE_DOMAIN/g" \
    -e "s/\${alert_email_from}/$SAMPLE_FROM/g" \
    -e "s/\${alert_email_platform}/$SAMPLE_PLATFORM/g" \
    -e "s/\${alert_email_expense}/$SAMPLE_EXPENSE/g" \
    -e "s/\${bucket}/$SAMPLE_BUCKET/g" \
    -e "s/\${region}/$SAMPLE_REGION/g" \
    -e "s/\${retention}/$SAMPLE_RETENTION/g" "$1" >"$2.tmp" || return 1
  if grep -n '\(^\|[^$]\)\${' "$2.tmp"; then
    echo "$1: unknown template variable (above)"
    return 1
  fi
  sed -e 's/\$\${/${/g' -e 's/%%{/%{/g' "$2.tmp" >"$2" && rm -f "$2.tmp"
}

# ---- 1. rules -------------------------------------------------------------------
section "1. rules (promtool)"
mkdir -p monitoring/tests/rendered   # git-ignored; the *-test.yml files read it
check "rules: extract .spec of the six PrometheusRules" bash -c '
  yq ".spec" k8s/expense/monitoring/rules/expense-rules.yaml >monitoring/tests/rendered/expense-rules.yaml &&
  yq ".spec" k8s/expense/monitoring/latency-rules.yaml >monitoring/tests/rendered/latency-rules.yaml &&
  yq ".spec" k8s/platform/rules/pod-health.yaml >monitoring/tests/rendered/pod-health.yaml &&
  yq ".spec" k8s/platform/rules/logging-pipeline.yaml >monitoring/tests/rendered/logging-pipeline.yaml &&
  yq ".spec" k8s/platform/rules/tracing-pipeline.yaml >monitoring/tests/rendered/tracing-pipeline.yaml &&
  yq ".spec" k8s/platform/rules/latency-ownership.yaml >monitoring/tests/rendered/latency-ownership.yaml'
check "rules: promtool check rules" promtool check rules \
  monitoring/tests/rendered/expense-rules.yaml monitoring/tests/rendered/latency-rules.yaml \
  monitoring/tests/rendered/pod-health.yaml monitoring/tests/rendered/logging-pipeline.yaml \
  monitoring/tests/rendered/tracing-pipeline.yaml monitoring/tests/rendered/latency-ownership.yaml
check "rules: promtool test rules (expense-rules, expense-mysql, pod-health, logging-pipeline, tracing-pipeline, latency-ownership)" bash -c \
  'cd monitoring/tests && promtool test rules expense-rules-test.yml expense-mysql-test.yml pod-health-test.yml logging-pipeline-test.yml tracing-pipeline-test.yml latency-ownership-test.yml'
# Class timing (README "Class timing vs production timing"): every alert fires within ~2-3 minutes.
# Only the SLO maths and the certificate may wait longer than 2m.
check "rules: no alerting rule (Prometheus or Loki) has for: longer than 2m, except SLO slow burn, 15d budget, CertExpiringSoon" bash -c "
  long=\"\$( { yq ea '.groups[].rules[] | select(has(\"alert\")) | .alert + \" \" + (.for // \"0m\")' monitoring/tests/rendered/*.yaml
             yq '.data[]' k8s/expense/monitoring/loki-rules.yaml | yq '.groups[].rules[] | select(has(\"alert\")) | .alert + \" \" + (.for // \"0m\")'; } |
    grep -v '^---' | grep -vE '^(AvailabilitySLOSlowBurn|LatencySLOSlowBurn|AvailabilitySLO15dOverBudget|CertExpiringSoon) ' |
    awk '{ v = \$2; n = v + 0; if (v ~ /h\$/) n *= 60; if (v ~ /s\$/) n /= 60; if (n > 2) print }')\" &&
  [ -z \"\$long\" ] || { echo \"for: longer than 2m: \$long\"; exit 1; }"
check "rules: every alert has a team label (platform rules: namespace monitoring on the tracing/latency ones)" bash -c "
  bad=\"\$(yq ea '[.groups[].rules[] | select(has(\"alert\")) | select(.labels.team == null and (.expr | test(\"namespace:team:info\") | not)) | .alert] | join(\" \")' monitoring/tests/rendered/*.yaml)\" &&
  [ -z \"\$bad\" ] || { echo \"no team: \$bad\"; exit 1; }"

# ---- 2. kps: render + helm template ----------------------------------------------
section "2. kube-prometheus-stack (helm template)"
# tf_default <variable>: the default of a variable in terraform/variables.tf
tf_default() { awk -v v="variable \"$1\"" 'index($0, v) == 1 { f = 1 } f && $1 == "default" { gsub(/"/, "", $3); print $3; exit }' terraform/variables.tf; }
KPS_VERSION="$(tf_default kps_chart_version)"
check "kps: render kps-values.yaml.tftpl (sample values)" render k8s/platform/kps-values.yaml.tftpl "$WORK/kps-values.yaml"
check "kps: helm template kube-prometheus-stack ${KPS_VERSION:-?} (version from terraform/variables.tf)" bash -c "
  [ -n '$KPS_VERSION' ] &&
  helm template kps kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts \
    --version '$KPS_VERSION' -n monitoring -f '$WORK/kps-values.yaml' >'$WORK/kps.yaml'"

# expect <name> <yq expression over ALL documents of the rendered chart> <expected output>
expect() {
  local got
  got="$(yq ea "$2" "$WORK/kps.yaml" 2>&1 | tr -d '\r' | grep -v '^---$')"
  if [ "$got" = "$3" ]; then pass "$1"; else echo "      expected: $3"; echo "      got:      $got"; fail "$1"; fi
}
if [ -s "$WORK/kps.yaml" ]; then
  expect "kps: Prometheus enforcedNamespaceLabel = namespace" 'select(.kind == "Prometheus") | .spec.enforcedNamespaceLabel' "namespace"
  expect "kps: Alertmanager selects AlertmanagerConfigs labelled release=kps" 'select(.kind == "Alertmanager") | .spec.alertmanagerConfigSelector.matchLabels.release' "kps"
  expect "kps: Alertmanager matcher strategy OnNamespace" 'select(.kind == "Alertmanager") | .spec.alertmanagerConfigMatcherStrategy.type' "OnNamespace"
  expect "kps: no kubernetes-apps default rules" '[select(.kind == "PrometheusRule" and .metadata.name == "kps-kubernetes-apps")] | length' "0"
  expect "kps: KSM exports the namespace label team" 'select(.kind == "Deployment" and .metadata.name == "kps-kube-state-metrics") | .spec.template.spec.containers[0].args[] | select(test("labels-allowlist"))' "--metric-labels-allowlist=namespaces=[team]"
  expect "kps: Grafana datasource Loki (uid loki, http://loki.monitoring.svc:3100)" 'select(.kind == "ConfigMap" and .metadata.name == "kps-grafana-datasource") | .data["datasource.yaml"] | from_yaml | .datasources[] | select(.uid == "loki") | .type + " " + .url' "loki http://loki.monitoring.svc:3100"
  expect "kps: Loki derived fields TraceID + TraceID (SQL) -> tempo" 'select(.kind == "ConfigMap" and .metadata.name == "kps-grafana-datasource") | .data["datasource.yaml"] | from_yaml | .datasources[] | select(.uid == "loki") | [.jsonData.derivedFields[] | .name + ">" + .datasourceUid] | join(",")' "TraceID>tempo,TraceID (SQL)>tempo"
  # Two escapes: the .tftpl has $$${...}; templatefile() leaves $${...} in the ConfigMap; Grafana
  # provisioning reads $$ as one $ (a single $ would be env-expanded to ""). Single quotes: no shell expansion.
  expect "kps: every Loki derived field url is \$\${__value.raw} in the provisioning file (Grafana gets \${__value.raw})" 'select(.kind == "ConfigMap" and .metadata.name == "kps-grafana-datasource") | .data["datasource.yaml"] | from_yaml | .datasources[] | select(.uid == "loki") | [.jsonData.derivedFields[] | .url] | join(",")' '$${__value.raw},$${__value.raw}'
  expect "kps: no unescaped \${ in the provisioned datasources (Grafana would expand it as an env var)" 'select(.kind == "ConfigMap" and .metadata.name == "kps-grafana-datasource") | .data["datasource.yaml"] | [match("(^|[^$])[$][{]"; "g")] | length' "0"
  expect "kps: Grafana datasource Tempo (uid tempo, http://tempo.monitoring.svc:3200)" 'select(.kind == "ConfigMap" and .metadata.name == "kps-grafana-datasource") | .data["datasource.yaml"] | from_yaml | .datasources[] | select(.uid == "tempo") | .type + " " + .url' "tempo http://tempo.monitoring.svc:3200"
  expect "kps: Grafana datasource CloudWatch (uid cloudwatch, Pod Identity = authType default)" 'select(.kind == "ConfigMap" and .metadata.name == "kps-grafana-datasource") | .data["datasource.yaml"] | from_yaml | .datasources[] | select(.uid == "cloudwatch") | .type + " " + .jsonData.authType + " " + .jsonData.defaultRegion' "cloudwatch default $SAMPLE_REGION"
  expect "kps: Prometheus exemplar links -> tempo (trace_id)" 'select(.kind == "ConfigMap" and .metadata.name == "kps-grafana-datasource") | .data["datasource.yaml"] | from_yaml | .datasources[] | select(.uid == "prometheus") | .jsonData.exemplarTraceIdDestinations[0] | .datasourceUid + " " + .name' "tempo trace_id"
  expect "kps: Prometheus exemplar storage + remote-write receiver (metrics-generator)" 'select(.kind == "Prometheus") | [(.spec.enableFeatures | join(",")), (.spec.exemplars.maxSize | tostring), (.spec.enableRemoteWriteReceiver | tostring)] | join(" ")' "exemplar-storage 100000 true"
  # Logins survive a Grafana restart: its database on a gp3 PVC; Recreate, since RWO can't be shared.
  expect "kps: Grafana PVC grafana (gp3, 1Gi, ReadWriteOnce) mounted, Deployment strategy Recreate" '[(select(.kind == "PersistentVolumeClaim" and .metadata.name == "grafana") | .spec.storageClassName + " " + .spec.resources.requests.storage + " " + (.spec.accessModes | join(","))), (select(.kind == "Deployment" and .metadata.name == "grafana") | .spec.strategy.type + " " + ([.spec.template.spec.volumes[] | select(.persistentVolumeClaim.claimName == "grafana")] | length | tostring))] | join(" | ")' "gp3 1Gi ReadWriteOnce | Recreate 1"
  expect "kps: Grafana service account grafana (Pod Identity association, cloudwatch.tf)" 'select(.kind == "Deployment" and .metadata.name == "grafana") | .spec.template.spec.serviceAccountName' "grafana"
fi

# ---- 3. alertmanager root config ---------------------------------------------------
section "3. Alertmanager root config (amtool)"
check "alertmanager: extract the root config from Secret alertmanager-kps-alertmanager" bash -c "
  yq 'select(.kind == \"Secret\" and .metadata.name == \"alertmanager-kps-alertmanager\") | .data[\"alertmanager.yaml\"]' '$WORK/kps.yaml' |
    tr -d '\r' | grep -v '^---\$' | base64 -d >'$WORK/am-root.yaml' && [ -s '$WORK/am-root.yaml' ]"
check "alertmanager: amtool check-config (root config)" amtool check-config "$WORK/am-root.yaml"

# ---- 4. routes: emulated Operator merge ------------------------------------------
# The Operator puts each AlertmanagerConfig's route IN FRONT of the root routes, with a
# namespace="<its namespace>" matcher (OnNamespace) and continue: true; receivers are
# renamed <namespace>/<name>/<receiver>. Built here from the rendered expense file, so the
# emulation follows that file. The real result: scripts/check.sh --live.
section "4. routes (root config + expense AlertmanagerConfig, merged like the Operator)"
check "routes: render alertmanagerconfig.yaml.tftpl (sample values)" \
  render k8s/expense/monitoring/alertmanagerconfig.yaml.tftpl "$WORK/amc.yaml"
check "routes: build the emulated generated config" bash -c "
  export AMC_PREFIX=\"\$(yq '.metadata.namespace + \"/\" + .metadata.name + \"/\"' '$WORK/amc.yaml')\" &&
  export TEAM_ROUTE=\"\$(yq -o=json -I=0 '{
      \"receiver\": strenv(AMC_PREFIX) + .spec.route.receiver,
      \"matchers\": [\"namespace=\\\"\" + .metadata.namespace + \"\\\"\"],
      \"continue\": true,
      \"routes\": [.spec.route.routes[] | {
        \"receiver\": strenv(AMC_PREFIX) + .receiver,
        \"matchers\": [.matchers[] | .name + (.matchType // \"=\") + \"\\\"\" + .value + \"\\\"\"]}]
    }' '$WORK/amc.yaml')\" &&
  export TEAM_RECEIVERS=\"\$(yq -o=json -I=0 '[.spec.receivers[] | {\"name\": strenv(AMC_PREFIX) + .name}]' '$WORK/amc.yaml')\" &&
  yq '.route.routes = [env(TEAM_ROUTE)] + .route.routes | .receivers += env(TEAM_RECEIVERS)' '$WORK/am-root.yaml' >'$WORK/am-emulated.yaml' &&
  amtool check-config '$WORK/am-emulated.yaml'"
if [ -s "$WORK/am-emulated.yaml" ]; then
  route_tests "$WORK/am-emulated.yaml" "route"
else
  fail "route tests skipped: no emulated config"
fi
# The Operator turns each inhibitRule into an inhibit_rules entry of the generated config and adds
# namespace="<its namespace>" to both sides (OnNamespace). Emulated the same way.
# build_inhibit: the expense inhibitRules as Alertmanager inhibit_rules (+ namespace matcher)
build_inhibit() {
  local ns rules
  ns="$(yq '.metadata.namespace' "$WORK/amc.yaml")" || return 1
  rules="$(NS="$ns" yq -o=json -I=0 '[.spec.inhibitRules[] | {
      "source_matchers": ([.sourceMatch[] | .name + (.matchType // "=") + "\"" + .value + "\""] + ["namespace=\"" + strenv(NS) + "\""]),
      "target_matchers": ([.targetMatch[] | .name + (.matchType // "=") + "\"" + .value + "\""] + ["namespace=\"" + strenv(NS) + "\""]),
      "equal": .equal}]' "$WORK/amc.yaml")" || return 1
  TEAM_INHIBIT="$rules" yq '.inhibit_rules = ((.inhibit_rules // []) + env(TEAM_INHIBIT))' "$WORK/am-emulated.yaml" >"$WORK/am-inhibit.yaml" &&
    amtool check-config "$WORK/am-inhibit.yaml"
}
check "inhibit: add the expense inhibitRules to the emulated config" build_inhibit
if [ -s "$WORK/am-inhibit.yaml" ]; then
  inhibit_tests "$WORK/am-inhibit.yaml" "inhibit"
else
  fail "inhibition tests skipped: no emulated config"
fi

# ---- 5. logs: Loki, Alloy, LogQL rules, the frontend's nginx config -----------------
section "5. logs (Loki, Alloy, LogQL rules, nginx)"
LOKI_VERSION="$(tf_default loki_chart_version)"
ALLOY_VERSION="$(tf_default alloy_chart_version)"
check "logs: render loki-values.yaml.tftpl (sample bucket/region/retention)" render k8s/platform/loki-values.yaml.tftpl "$WORK/loki-values.yaml"
check "logs: helm template loki ${LOKI_VERSION:-?} (community chart, version from terraform/variables.tf)" bash -c "
  [ -n '$LOKI_VERSION' ] &&
  helm template loki loki --repo https://grafana-community.github.io/helm-charts \
    --version '$LOKI_VERSION' -n monitoring -f '$WORK/loki-values.yaml' >'$WORK/loki.yaml'"
# expect_in <file> <name> <yq expression over all documents> <expected output>
expect_in() {
  local got
  got="$(yq ea "$3" "$1" 2>&1 | tr -d '\r' | grep -v '^---$')"
  if [ "$got" = "$4" ]; then pass "$2"; else echo "      expected: $4"; echo "      got:      $got"; fail "$2"; fi
}
if [ -s "$WORK/loki.yaml" ]; then
  expect_in "$WORK/loki.yaml" "logs: one Loki StatefulSet, 1 replica, service account loki" 'select(.kind == "StatefulSet") | .metadata.name + " " + (.spec.replicas | tostring) + " " + .spec.template.spec.serviceAccountName' "loki 1 loki"
  expect_in "$WORK/loki.yaml" "logs: Service loki has port 3100 (Alloy, Grafana, ruler URLs)" 'select(.kind == "Service" and .metadata.name == "loki") | .spec.ports[] | select(.port == 3100) | .name' "http-metrics"
  expect_in "$WORK/loki.yaml" "logs: rules sidecar watches loki_rule=1 in ALL namespaces into /rules/fake" 'select(.kind == "StatefulSet") | .spec.template.spec.containers[] | select(.name == "loki-sc-rules") | [.env[] | select(.name == "LABEL" or .name == "LABEL_VALUE" or .name == "NAMESPACE" or .name == "FOLDER") | .value] | join(" ")' "loki_rule 1 /rules/fake ALL"
  expect_in "$WORK/loki.yaml" "logs: Loki config: tenantless, retention, ruler -> kps Alertmanager" 'select(.kind == "ConfigMap" and .metadata.name == "loki") | .data["config.yaml"] | from_yaml | [.auth_enabled, .limits_config.retention_period, .compactor.retention_enabled, .ruler.alertmanager_url] | map(tostring) | join(" ")' "false ${SAMPLE_RETENTION}h true http://kps-alertmanager.monitoring.svc:9093"
  expect_in "$WORK/loki.yaml" "logs: no access keys in the Loki config (Pod Identity)" 'select(.kind == "ConfigMap" and .metadata.name == "loki") | .data["config.yaml"] | from_yaml | [.. | select(key == "access_key_id" or key == "secret_access_key" or key == "accessKeyId" or key == "secretAccessKey") | select(. != null)] | length' "0"
fi
check "logs: helm template alloy ${ALLOY_VERSION:-?} with config.alloy" bash -c "
  [ -n '$ALLOY_VERSION' ] &&
  F=k8s/platform/alloy/config.alloy yq -n '.alloy.configMap.content = load_str(strenv(F))' >'$WORK/alloy-content.yaml' &&
  helm template alloy alloy --repo https://grafana.github.io/helm-charts --version '$ALLOY_VERSION' -n monitoring \
    -f k8s/platform/alloy-values.yaml -f '$WORK/alloy-content.yaml' >'$WORK/alloy.yaml'"
if [ -s "$WORK/alloy.yaml" ]; then
  expect_in "$WORK/alloy.yaml" "logs: Alloy is a DaemonSet that rolls on a config change (checksum/config)" 'select(.kind == "DaemonSet") | .spec.template.metadata.annotations | has("checksum/config")' "true"
fi
check "logs: alloy fmt (config.alloy is formatted)" alloy fmt --test k8s/platform/alloy/config.alloy
check "logs: alloy validate (config.alloy)" alloy validate k8s/platform/alloy/config.alloy
check "logs: no double curly braces in config.alloy (the chart runs it through Helm tpl)" bash -c '! grep -n "{{" k8s/platform/alloy/config.alloy'

check "logs: extract the expense LogQL rules (ConfigMap expense-loki-rules)" bash -c "
  yq '.data[\"expense-logs.yaml\"]' k8s/expense/monitoring/loki-rules.yaml >'$WORK/expense-logs.yaml' && [ -s '$WORK/expense-logs.yaml' ]"
check "logs: lokitool rules lint (LogQL parses)" lokitool rules lint --dry-run "$WORK/expense-logs.yaml"
check "logs: lokitool rules check" lokitool rules check "$WORK/expense-logs.yaml"
check "logs: every LogQL alert carries team=expense, namespace=expense, severity, annotation logql" bash -c "
  bad=\"\$(yq '[.groups[].rules[] | select(.labels.team != \"expense\" or .labels.namespace != \"expense\" or .labels.severity == null or .annotations.logql == null) | .alert] | join(\" \")' '$WORK/expense-logs.yaml')\" &&
  [ -z \"\$bad\" ] || { echo \"missing labels/annotation: \$bad\"; exit 1; }"

# nginx -t with the frontend image's own nginx (and its nginx.conf, which loads ngx_otel_module and
# includes our file inside http {}). "backend" (upstream) and the otel exporter host must resolve at
# config test time: both mapped to 127.0.0.1.
nginx_test() {
  local conf="$WORK/default.conf" image runtime
  yq 'select(.kind == "ConfigMap" and .metadata.name == "frontend-nginx") | .data["default.conf"]' k8s/expense/app/frontend.yaml >"$conf" &&
    [ -s "$conf" ] || { echo "no default.conf in k8s/expense/app/frontend.yaml"; return 1; }
  image="$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "frontend") | .image' k8s/expense/app/frontend.yaml)"
  echo "image: $image"
  runtime="$(command -v docker || command -v podman)"
  if [ -n "$runtime" ]; then
    "$runtime" run --rm --add-host backend:127.0.0.1 --add-host alloy.monitoring.svc.cluster.local:127.0.0.1 --entrypoint nginx \
      -v "$conf:/etc/nginx/conf.d/default.conf:ro" "$image" -t
  elif kubectl get --raw /version >/dev/null 2>&1; then
    kubectl -n default run "nginx-t-$$" --rm -i --quiet --restart=Never --image="$image" --command -- \
      sh -c 'echo "127.0.0.1 backend alloy.monitoring.svc.cluster.local" >>/etc/hosts && cat >/etc/nginx/conf.d/default.conf && nginx -t' <"$conf"
  else
    echo "no docker/podman here and no cluster access: run it on the workstation (pod in namespace default)"
    return 1
  fi
}
check "logs: nginx -t of the frontend's default.conf (image's nginx + otel module)" nginx_test
# The blackbox probe app_ready hits /api/health/ready through the ALB every scrape: that location
# must not trace (an nginx SERVER span + span metrics per probe), but must proxy like /api/.
check "logs: nginx location /api/health/ has otel_trace off, proxies to backend_api with X-Request-ID" bash -c '
  yq "select(.kind == \"ConfigMap\" and .metadata.name == \"frontend-nginx\") | .data[\"default.conf\"]" k8s/expense/app/frontend.yaml |
    awk "/location \/api\/health\/ \{/ { f = 1 } f { print } f && /^ *\}/ { exit }" >"$1"
  cat "$1"
  grep -qE "^ *otel_trace off;" "$1" && grep -qE "^ *proxy_pass http://backend_api;" "$1" &&
    grep -qE "^ *proxy_set_header X-Request-ID \\\$request_id;" "$1" && ! grep -q otel_trace_context "$1"' _ "$WORK/health-location.conf"
# The otel module fills $otel_trace_id for every request, traced or not: the log gets the id only
# through the $traced maps, and every location that traces sets $traced 1 (no "trace not found").
check "logs: nginx logs trace_id/span_id only for traced requests (\$traced maps; every otel_trace on sets \$traced 1)" bash -c '
  yq "select(.kind == \"ConfigMap\" and .metadata.name == \"frontend-nginx\") | .data[\"default.conf\"]" k8s/expense/app/frontend.yaml >"$1"
  grep -qF "\"trace_id\":\"\$log_trace_id\"" "$1" && grep -qF "\"span_id\":\"\$log_span_id\"" "$1" &&
    ! grep -nE "^ *.\"(trace|span)_id\":\"\\\$otel_" "$1" &&
    grep -qE "^ *map \\\$traced \\\$log_trace_id \{" "$1" && grep -qE "^ *map \\\$traced \\\$log_span_id \{" "$1" &&
    grep -qE "^ *set \\\$traced \"\";" "$1" &&
    [ "$(grep -cE "^ *otel_trace on;" "$1")" = "$(grep -cE "^ *set \\\$traced 1;" "$1")" ] &&
    awk "/location \/api\/ \{/ { f = 1 } f && /set \\\$traced 1;/ { ok = 1 } f && /^ *\}/ { exit } END { exit !ok }" "$1"' _ "$WORK/nginx-traced.conf"
# MySQL was OOMKilled at 512Mi under normal load (474-508 MiB): request >= 768Mi, limit >= 1536Mi, a cpu
# request and no cpu limit; the buffer pool set explicitly in mysql-config and the same value in
# restore-mysql.sh (what D13 restores); mysql-0 rolls on a config change (config-hash).
check "mysql: request >= 768Mi, limit >= 1536Mi, no cpu limit; innodb_buffer_pool_size explicit = restore-mysql.sh; config-hash" bash -c '
  f=k8s/expense/app/mysql.yaml
  mi() { case "$1" in *Gi) echo $(( ${1%Gi} * 1024 ));; *Mi) echo "${1%Mi}";; *) echo 0;; esac; }
  r=$(yq "select(.kind == \"StatefulSet\") | .spec.template.spec.containers[] | select(.name == \"mysql\") | .resources" "$f")
  req=$(yq ".requests.memory" <<<"$r"); lim=$(yq ".limits.memory" <<<"$r")
  echo "mysql memory request $req, limit $lim, cpu limit $(yq ".limits.cpu" <<<"$r")"
  [ "$(mi "$req")" -ge 768 ] && [ "$(mi "$lim")" -ge 1536 ] && [ "$(yq ".limits.cpu" <<<"$r")" = null ] &&
    [ "$(yq ".requests.cpu" <<<"$r")" != null ] || exit 1
  bp=$(yq "select(.kind == \"ConfigMap\" and .metadata.name == \"mysql-config\") | .data[]" "$f" | sed -n "s/^innodb_buffer_pool_size *= *\([0-9]*\)M$/\1/p")
  echo "innodb_buffer_pool_size ${bp:-not set}M"
  [ -n "$bp" ] && grep -q "innodb_buffer_pool_size = $((bp * 1024 * 1024));" drills/db/restore-mysql.sh &&
    [ "$(yq "select(.kind == \"StatefulSet\") | .spec.template.metadata.annotations[\"config-hash\"]" "$f")" = CONFIG_HASH_SET_BY_TERRAFORM ] &&
    grep -q "local.mysql_config_hash" terraform/k8s-expense.tf && grep -q "PodOOMKilled" drills/README.md'
# mysql.yaml has two ConfigMaps (mysql-initdb, mysql-config); only mysql-config has zz-lab.cnf. A hash that
# picks every ConfigMap fails at plan time ("Invalid index"), which terraform validate does not see.
check "mysql: mysql_config_hash picks the ConfigMap by name; mysql-config has key zz-lab.cnf" bash -c '
  grep -qF "yamldecode(d).metadata.name == \"mysql-config\"" terraform/k8s-expense.tf &&
    [ "$(yq "select(.kind == \"ConfigMap\" and .metadata.name == \"mysql-config\") | .data | has(\"zz-lab.cnf\")" k8s/expense/app/mysql.yaml)" = true ]'
# Drill T7 samples with $sampled: its snippet must change the maps too, or unsampled lines log a dead id.
check "drills: T7 changes the trace-id maps to \"\$traced\$sampled\" (no id for unsampled requests)" \
  grep -qF 'map "$traced$sampled"' drills/traces/T7-sampling.md

# ---- 6. dashboards ------------------------------------------------------------------
# Every query of every dashboard, Grafana variables replaced ($__rate_interval -> 5m,
# $__range -> 1h, $__interval / $__auto -> 1m, any other $var -> .*):
#   PromQL (datasource prometheus) -> recording rules -> promtool check rules
#   LogQL  (datasource loki)       -> metric queries as they are, log queries wrapped in
#                                     count_over_time(... [1m]) -> lokitool rules lint
section "6. dashboard queries (promtool, lokitool)"
check "dashboards: valid JSON" bash -c 'for f in k8s/*/dashboards/*.json; do jq empty "$f" || { echo "$f"; exit 1; }; done'
# Expense / Panel types hid a MySQL outage: a gauge/stat that shows the last value of a [5m] rate is
# "now", not the picked range, and must say "(now" in its title; up{} is not the health of MySQL
# (the exporter sidecar stays up while mysqld restarts); restarts show as annotations.
check "panel types: no gauge/stat shows lastNotNull of a [5m] rate without \"(now\" in its title; App health, not up{}; restart annotations" \
  jq -e '
    ([.panels[] | select(.type == "gauge" or .type == "stat")
      | select((.options.reduceOptions.calcs // []) | index("lastNotNull"))
      | select(any(.targets[]; .expr | test("rate\\([^)]*\\[5m\\]")))
      | select(.title | contains("(now") | not) | .title] | length == 0)
    and ([.panels[] | select(.title == "App health") | .targets[].expr] as $e
      | ($e | length) > 0 and all($e[]; test("\\bup\\{") | not) and any($e[]; test("mysql_up")))
    and any(.annotations.list[]; .expr | test("kube_pod_container_status_restarts_total"))
    and any(.panels[]; .title | test("selected range"))' k8s/expense/dashboards/expense-panels.json
# request-journey: every CloudWatch query carries this stack's ALB (and, for TargetResponseTime,
# RequestCount and HTTPCode_Target_*, one of the two frontend target groups) LITERALLY: placeholders
# Terraform fills in (k8s-expense.tf). No $variable in CloudWatch dimensions (it gave "no data" while
# the same literal query worked in Explore), no CloudWatch query variable that picks an old ALB.
check "request-journey: CloudWatch dimensions = Terraform values, TargetGroup on TG metrics" bash -c '
  f=k8s/expense/dashboards/request-journey.json
  grep -q __ALB_ARN_SUFFIX__ terraform/k8s-expense.tf && grep -q __FRONTEND_TG_ARN_SUFFIX__ terraform/k8s-expense.tf &&
  grep -q __FRONTEND_API_TG_ARN_SUFFIX__ terraform/k8s-expense.tf &&
  jq -e "[.templating.list[] | select(.type==\"query\" and (.datasource.type? // \"\")==\"cloudwatch\")] | length == 0" "$f" >/dev/null &&
  jq -e "[.panels[].targets[]? | select(.datasource.type==\"cloudwatch\")] as \$t
         | (\$t | length) > 0
           and (\$t | all(.namespace==\"AWS/ApplicationELB\" and .matchExact==true
                          and .dimensions.LoadBalancer==[\"__ALB_ARN_SUFFIX__\"]
                          and (.dimensions | tostring | contains(\"\$\") | not)))
           and (\$t | map(select(.metricName | test(\"^(TargetResponseTime|RequestCount|HTTPCode_Target_)\")))
                    | all(.dimensions.TargetGroup==[\"__FRONTEND_TG_ARN_SUFFIX__\"] or .dimensions.TargetGroup==[\"__FRONTEND_API_TG_ARN_SUFFIX__\"]))" "$f" >/dev/null'
# The ALB source of the segments is the /api/* target group (the frontend group also counts pages
# and static files); "Requests in the window" shows both groups' counts.
check "request-journey: segments and Sources use the /api target group; Requests shows ALB /api and ALB all paths" bash -c '
  f=k8s/expense/dashboards/request-journey.json
  for t in "Segments of one average /api/ request (ms)" "Sources (avg ms, last 5m)"; do
    jq -e --arg t "$t" "[.panels[] | select(.title == \$t) | .targets[] | select(.refId == \"ALB\") | .dimensions.TargetGroup[0]] == [\"__FRONTEND_API_TG_ARN_SUFFIX__\"]" $f >/dev/null ||
      { echo "$t: ALB not on the /api target group"; exit 1; }
  done
  jq -e "[.panels[] | select(.title == \"Requests in the window (per 5 min)\") | .targets[] | select(.metricName == \"RequestCount\") | .dimensions.TargetGroup[0]] | sort == [\"__FRONTEND_API_TG_ARN_SUFFIX__\", \"__FRONTEND_TG_ARN_SUFFIX__\"]" $f >/dev/null'
# The /api/* target group: a listener rule with host AND path, checked before the host rule (lower
# priority number), the same port and health check as the frontend group; a second TargetGroupBinding
# on the same Service; destroyed before the LB controller (frontend_tgb depends_on); the README's
# finalizer fallback names it; alb-request.sh prints the target group of the line.
check "alb: target group expense-frontend-api: path rule /api/* ahead of the host rule, TGB frontend-api, destroy order" bash -c '
  fp=$(sed -n "s/^ *frontend-api *= *{ *route *= *\"frontend\", *paths *= *\[\"\/api\/\*\"\], *priority *= *\([0-9]*\) *}.*/\1/p" terraform/locals.tf)
  hp=$(sed -n "s/^ *frontend *= *{.*priority *= *\([0-9]*\) *}.*/\1/p" terraform/locals.tf)
  echo "path rule priority ${fp:-?}, host rule priority ${hp:-?}"
  [ -n "$fp" ] && [ -n "$hp" ] && [ "$fp" -lt "$hp" ] || exit 1
  grep -q "resource \"aws_lb_target_group\" \"path_route\"" terraform/alb.tf && grep -q "path_pattern" terraform/alb.tf &&
    grep -q "port *= local.routes\[each.value.route\].port" terraform/alb.tf &&
    grep -q "path *= local.routes\[each.value.route\].health" terraform/alb.tf || { echo "alb.tf: path_route group/rule"; exit 1; }
  [ "$(yq ea "[select(.kind == \"TargetGroupBinding\") | .metadata.name + \">\" + .spec.targetGroupName + \">\" + .spec.serviceRef.name] | join(\",\")" k8s/expense/app/targetgroupbinding.yaml)" = "frontend>expense-frontend>frontend,frontend-api>expense-frontend-api>frontend" ] ||
    { echo "targetgroupbinding.yaml: expected frontend and frontend-api on Service frontend"; exit 1; }
  awk "/resource \"kubectl_manifest\" \"frontend_tgb\"/,/^}/" terraform/k8s-expense.tf | grep -q "aws_lb_target_group.path_route" &&
    awk "/resource \"kubectl_manifest\" \"frontend_tgb\"/,/^}/" terraform/k8s-expense.tf | grep -q "helm_release.lb_controller" ||
    { echo "frontend_tgb must depend on the LB controller and the path_route target group"; exit 1; }
  grep -q "patch targetgroupbinding frontend-api" README.md || { echo "README: finalizer fallback for frontend-api"; exit 1; }
  grep -q "^target group  *{f\[16\]}" scripts/alb-request.sh || { echo "alb-request.sh does not print the target group"; exit 1; }'
# Segments: a number only when the sources count the same requests. Each segment S* is multiplied by a
# gate, $GATE (nginx, backend histogram and backend log counts within 10 %, each >= 30) or, for
# ALB -> nginx, $GATE_ALB (ALB /api vs nginx /api); a gate is $OK / $OK: 1, or NaN (0/0) when the
# counts disagree, shown as "not enough matching requests" (value mapping null+nan). Grafana's math
# expressions: every $ref must be a query of the panel, parentheses balanced, only + - * / and the
# comparisons, && ||, numbers and abs().
check "request-journey: every segment is gated by matching request counts; the expressions parse" bash -c '
  f=k8s/expense/dashboards/request-journey.json
  jq -r ".panels[] | select(.title == \"Segments of one average /api/ request (ms)\") | . as \$p | [.targets[].refId] as \$ids
    | .targets[] | select(.datasource.type == \"__expr__\") | [.refId, .type, (.expression // \"\"), (\$ids | join(\" \"))] | @tsv" $f >"$1"
  [ -s "$1" ] || { echo "no expressions"; exit 1; }
  bad=0
  while IFS=$(printf "\t") read -r ref typ ex ids; do
    for r in $(grep -oE "\\\$[A-Za-z0-9_]+" <<<"$ex" | tr -d "$"); do
      grep -qw -- "$r" <<<"$ids" || { echo "$ref: unknown query \$$r"; bad=1; }
    done
    [ "$typ" = math ] || continue
    rest=$(sed -E "s/\\\$[A-Za-z0-9_]+//g; s/abs\(/(/g; s/[0-9.]+//g; s/(<=|>=|==|!=|&&|\|\|)//g; s/[-+*\/<>() ]//g" <<<"$ex")
    [ -z "$rest" ] || { echo "$ref: unexpected \"$rest\" in: $ex"; bad=1; }
    o=$(tr -cd "(" <<<"$ex" | wc -c); c=$(tr -cd ")" <<<"$ex" | wc -c)
    [ "$o" = "$c" ] || { echo "$ref: parentheses ( $o ) $c"; bad=1; }
    case "$ref" in
      S1_*) [[ "$ex" == *") * \$GATE_ALB" ]] || { echo "$ref: not multiplied by \$GATE_ALB"; bad=1; } ;;
      S[0-9]_*) [[ "$ex" == *") * \$GATE" ]] || { echo "$ref: not multiplied by \$GATE"; bad=1; } ;;
      GATE) [ "$ex" = "\$OK / \$OK" ] || { echo "GATE must be \$OK / \$OK"; bad=1; } ;;
      GATE_ALB) [ "$ex" = "\$OK_ALB / \$OK_ALB" ] || { echo "GATE_ALB must be \$OK_ALB / \$OK_ALB"; bad=1; } ;;
    esac
  done <"$1"
  [ "$(grep -c "^S[0-9]_" "$1")" = 7 ] || { echo "expected 7 segments S1..S7"; bad=1; }
  grep -q "^OK	math	.*\$rCNGX.*\$rCBE.*\$rCBEL.*>= 30" "$1" || { echo "OK: nginx, histogram, log counts and >= 30"; bad=1; }
  grep -q "^OK_ALB	math	.*\$rCALBAPI.*\$rCNGX.*>= 30" "$1" || { echo "OK_ALB: ALB /api vs nginx and >= 30"; bad=1; }
  jq -e ".panels[] | select(.title == \"Segments of one average /api/ request (ms)\") | (.fieldConfig.defaults.mappings[0].options | .match == \"null+nan\" and .result.text == \"not enough matching requests\") and (.description | startswith(\"Averages only subtract if they count the same requests\"))" $f >/dev/null ||
    { echo "value mapping null+nan -> not enough matching requests, or the description rule, missing"; bad=1; }
  exit $bad' _ "$WORK/segments-expr.tsv"
# dashboard_rules <prometheus|loki>: every target of that datasource type as a rule group
dashboard_rules() {
  jq -s --arg ds "$1" '{groups: [{name: "dashboards", rules: (
      [.[] | .. | objects | select(has("targets")) | . as $p | .targets[]
        | select(((.datasource.type // $p.datasource.type) // "prometheus") == $ds) | .expr | strings]
      | map(gsub("\\$__rate_interval"; "5m") | gsub("\\$__range"; "1h") | gsub("\\$__interval"; "1m") | gsub("\\$__auto"; "1m")
            | gsub("\\$[A-Za-z_][A-Za-z0-9_]*"; ".*")
            | if $ds == "loki" and startswith("{") then "count_over_time(" + . + " [1m])" else . end)
      | to_entries | map({record: ("dashboard:query" + (.key | tostring)), expr: .value}))}]}' k8s/*/dashboards/*.json
}
check "dashboards: every PromQL query parses (promtool)" bash -c "
  $(declare -f dashboard_rules); dashboard_rules prometheus >'$WORK/dashboard-promql.json' &&
  echo \"\$(jq '.groups[0].rules | length' '$WORK/dashboard-promql.json') queries\" &&
  promtool check rules '$WORK/dashboard-promql.json'"
check "dashboards: every LogQL query parses (lokitool)" bash -c "
  $(declare -f dashboard_rules); dashboard_rules loki | yq -P >'$WORK/dashboard-logql.yaml' &&
  echo \"\$(yq '.groups[0].rules | length' '$WORK/dashboard-logql.yaml') queries\" &&
  lokitool rules lint --dry-run '$WORK/dashboard-logql.yaml'"

# ---- 7. traces: Tempo ------------------------------------------------------------------
section "7. traces (Tempo helm template)"
# check-netem.sh reads the pod's own output with kubectl logs. kubectl debug with attach mixed API
# warnings into that output, and every node came out UNKNOWN: it must not come back.
check "traces: drills/traces/check-netem.sh: bash -n, shellcheck (if installed), no --attach" bash -c '
  bash -n drills/traces/check-netem.sh || exit 1
  if command -v shellcheck >/dev/null; then shellcheck drills/traces/check-netem.sh || exit 1; else echo "(shellcheck not installed: skipped)"; fi
  ! grep -n -- "--attach" drills/traces/check-netem.sh'
# The backend image tag is written in three places of backend.yaml (image, APP_REF, service.version)
# and documented in monitoring/versions.md (the last "Backend image" row): all four must agree.
check "traces: backend image tag = APP_REF = service.version = last backend row of monitoring/versions.md" bash -c '
  f=k8s/expense/app/backend.yaml
  img=$(yq "select(.kind == \"Deployment\") | .spec.template.spec.containers[] | select(.name == \"backend\") | .image" $f | sed "s/.*://")
  ref=$(yq "select(.kind == \"Deployment\") | .spec.template.spec.containers[] | select(.name == \"backend\") | .env[] | select(.name == \"APP_REF\") | .value" $f)
  ver=$(yq "select(.kind == \"Deployment\") | .spec.template.spec.containers[] | select(.name == \"backend\") | .env[] | select(.name == \"OTEL_RESOURCE_ATTRIBUTES\") | .value" $f | tr , "\n" | sed -n "s/^service.version=//p")
  doc=$(grep -o "^| Backend image .joindevops/expense-backend:[^\`]*" monitoring/versions.md | tail -n1 | sed "s/.*://")
  echo "image $img, APP_REF $ref, service.version $ver, versions.md $doc"
  [ -n "$img" ] && [ "$img" = "$ref" ] && [ "$img" = "$ver" ] && [ "$img" = "$doc" ]'
TEMPO_VERSION="$(tf_default tempo_chart_version)"
TEMPO_RETENTION="$(tf_default tempo_retention_hours)"
# Same template variable names as Loki's values (bucket, region, retention): own sample values.
render_tempo() { SAMPLE_BUCKET="expense-tempo-123456789012-$SAMPLE_REGION" SAMPLE_RETENTION="$TEMPO_RETENTION" render "$@"; }
check "traces: render tempo-values.yaml.tftpl (sample bucket/region, retention ${TEMPO_RETENTION:-?}h)" render_tempo k8s/platform/tempo-values.yaml.tftpl "$WORK/tempo-values.yaml"
check "traces: helm template tempo ${TEMPO_VERSION:-?} (community chart, version from terraform/variables.tf)" bash -c "
  [ -n '$TEMPO_VERSION' ] &&
  helm template tempo tempo --repo https://grafana-community.github.io/helm-charts \
    --version '$TEMPO_VERSION' -n monitoring -f '$WORK/tempo-values.yaml' >'$WORK/tempo.yaml'"
if [ -s "$WORK/tempo.yaml" ]; then
  expect_in "$WORK/tempo.yaml" "traces: one Tempo StatefulSet, 1 replica, service account tempo (Pod Identity)" 'select(.kind == "StatefulSet") | .metadata.name + " " + (.spec.replicas | tostring) + " " + .spec.template.spec.serviceAccountName' "tempo 1 tempo"
  expect_in "$WORK/tempo.yaml" "traces: Service tempo has 3200 (query, metrics) and 4317 (OTLP from Alloy)" 'select(.kind == "Service" and .metadata.name == "tempo") | [.spec.ports[] | select(.port == 3200 or .port == 4317) | .name] | join(",")' "tempo-prom-metrics,grpc-tempo-otlp"
  expect_in "$WORK/tempo.yaml" "traces: S3 backend in the sample region, retention ${TEMPO_RETENTION}h" 'select(.kind == "ConfigMap" and .metadata.name == "tempo") | .data["tempo.yaml"] | from_yaml | [.storage.trace.backend, .storage.trace.s3.region, .backend_worker.compaction.block_retention] | join(" ")' "s3 $SAMPLE_REGION ${TEMPO_RETENTION}h"
  expect_in "$WORK/tempo.yaml" "traces: metrics-generator remote-writes to kps Prometheus with exemplars" 'select(.kind == "ConfigMap" and .metadata.name == "tempo") | .data["tempo.yaml"] | from_yaml | .metrics_generator.storage.remote_write[0] | .url + " " + (.send_exemplars | tostring)' "http://kps-prometheus.monitoring.svc:9090/api/v1/write true"
  expect_in "$WORK/tempo.yaml" "traces: no access keys in the Tempo config (Pod Identity)" 'select(.kind == "ConfigMap" and .metadata.name == "tempo") | .data["tempo.yaml"] | from_yaml | [.. | select(key == "access_key" or key == "secret_key" or key == "access_key_id" or key == "secret_access_key") | select(. != null and . != "")] | length' "0"
fi
if [ -s "$WORK/alloy.yaml" ]; then
  expect_in "$WORK/alloy.yaml" "traces: Service alloy has OTLP 4317/4318 and internalTrafficPolicy Local (spans stay on the node)" 'select(.kind == "Service" and .metadata.name == "alloy") | ([.spec.ports[] | select(.port == 4317 or .port == 4318) | .name] | join(",")) + " " + .spec.internalTrafficPolicy' "otlp-grpc,otlp-http Local"
fi

# ---- 8. load test and drill files ------------------------------------------------------------
section "8. load test (k6) and drill files"
# Every tracked .sh is committed executable (git mode 100755); a 100644 file gives students
# "Permission denied" on ./drills/db/restore-mysql.sh and the like. Fix: git update-index --chmod=+x <file>
check "scripts: every tracked .sh file is mode 100755 in git" bash -c '
  bad=$(git ls-files -s -- "*.sh" | awk "\$1 != \"100755\" {print \$4}")
  [ -z "$bad" ] || { echo "not 100755:"; echo "$bad"; exit 1; }'
# k6_inspect <scenario>: the script parses and k6 builds that scenario (k6 inspect runs the init code)
k6_inspect() {
  command -v k6 >/dev/null || { echo "(k6 not installed: skipped; the workstation userdata installs it)"; return 0; }
  k6 inspect -e DOMAIN=example.com -e SCENARIO="$1" load/journey.js | jq -e --arg s "$1" '.scenarios | has($s)' >/dev/null
}
for sc in journey export signup-burst; do
  check "load: k6 inspect load/journey.js -e SCENARIO=$sc" k6_inspect "$sc"
done
# The journey's accounts are made in setup(), before the measured run: five sign-ups at the same
# instant made the first minutes' averages and p99 about bcrypt, not about the expense requests.
check "load: journey.js signs up in setup(), not in the measured iterations; record() only for expense requests" bash -c '
  f=load/journey.js
  grep -q "^export function setup()" $f &&
    ! awk "/^function journey\(/,/^}/" $f | grep -q "signUp" &&
    [ "$(grep -c "^  record(res);" $f)" = 2 ]'
# The journey runs for -e DURATION (default 3m); its VUs stay 5 (setup() signs up one account per VU).
check "load: journey runs 5 VUs for -e DURATION (default 3m, 30m when set), rejects DURATION=30" bash -c '
  command -v k6 >/dev/null || { echo "(k6 not installed: skipped)"; exit 0; }
  i() { k6 inspect -e DOMAIN=example.com "$@" load/journey.js | jq -r ".scenarios.journey | \"\(.vus) \(.duration)\""; }
  [ "$(i)" = "5 3m0s" ] && [ "$(i -e DURATION=30m)" = "5 30m0s" ] &&
    ! k6 inspect -e DOMAIN=example.com -e DURATION=30 load/journey.js >/dev/null 2>&1'
check "load: k6 rejects SCENARIO=signup-burst -e N=0 (N must be 1-20)" bash -c '
  command -v k6 >/dev/null || { echo "(k6 not installed: skipped)"; exit 0; }
  ! k6 inspect -e DOMAIN=example.com -e SCENARIO=signup-burst -e N=0 load/journey.js >/dev/null 2>&1'
# D20: the drill file has the sections of the other DB drills and is in both tables of drills/README.md,
# but not in the game-day pool (gameday.sh).
check "drills: D20 file (Owner, Break, Watch, Explain, Discuss, Undo), in drills/README.md (DB table + matrix), not in gameday.sh" bash -c '
  f=drills/db/D20-signup-burst.md
  for h in "^\*\*Owner:\*\* expense" "^## Break" "^## Watch" "^## Explain" "^## Discuss" "^## Undo" "SCENARIO=signup-burst -e N=1" "SCENARIO=signup-burst -e N=5"; do
    grep -qE -- "$h" $f || { echo "$f: missing $h"; exit 1; }
  done
  grep -q "^| \[D20\](db/D20-signup-burst.md) |" drills/README.md || { echo "D20 not in the DB table"; exit 1; }
  grep -q "^| D20 | " drills/README.md || { echo "D20 not in the matrix"; exit 1; }
  ! grep -n "D20" drills/db/gameday.sh'
# T1: nginx names its span after the location: /api/ for every API call (seen live).
check "drills: T1 names the nginx span /api/ (not /api/expenses)" bash -c '
  grep -q "nginx SERVER \`/api/\`" drills/traces/T1-first-trace.md && ! grep -n "nginx SERVER \`/api/expenses\`" drills/traces/T1-first-trace.md'
# Measured 2026-12-16: backend spans end after the nginx span on the same node too (timestamp
# resolution and when each side ends its span), so no drill may promise bars nest across services.
check "drills: T1 says children nest within one service only, parent/child from the ids; no drill says otherwise" bash -c '
  grep -q "Within one service, children sit inside" drills/traces/T1-first-trace.md &&
  grep -q "come from the ids" drills/traces/T1-first-trace.md &&
  ! grep -rn "children inside their parent" drills/'
# The workstation installs k6 from dl.k6.io (README "Load test") and ws-check shows its version.
check "workstation: userdata installs k6 (dnf, dl.k6.io repo.rpm) and ws-check runs k6 version" bash -c '
  f=terraform/templates/workstation.sh.tftpl
  grep -q "install -y https://dl.k6.io/rpm/repo.rpm" $f && grep -q "install -y k6\$" $f && grep -q "^run k6 version\$" $f'
# Nodes: On-Demand by default (Spot reclaims mid-class left stateful pods Pending: README "Spot").
check "nodes: node_capacity_type default ON_DEMAND; tfvars example shows both values; README has the Spot recovery" bash -c '
  d=$(awk "/variable \"node_capacity_type\"/ { f = 1 } f && \$1 == \"default\" { gsub(/\"/, \"\", \$3); print \$3; exit }" terraform/variables.tf)
  echo "default: ${d:-?}"
  [ "$d" = ON_DEMAND ] &&
    grep -q "^# node_capacity_type = \"ON_DEMAND\"" terraform/terraform.tfvars.example &&
    grep -q "^# node_capacity_type = \"SPOT\"" terraform/terraform.tfvars.example &&
    grep -q "^### Spot" README.md && grep -q "scale statefulset tempo --replicas=0" README.md'

# ---- 9. AIOps agent (v1.5.0, docs/aiops-agent.md) ----------------------------------
section "9. AIOps agent"
check "aiops: manifests parse (rbac, networkpolicy, monitoring)" bash -c '
  for f in k8s/platform/aiops-agent/rbac.yaml k8s/platform/aiops-agent/networkpolicy.yaml k8s/platform/aiops-agent/monitoring.yaml; do
    yq -e "." "$f" >/dev/null || { echo "$f does not parse"; exit 1; }
  done'
# The read-only rule, statically: every verb in the agent's RBAC is get, list or watch, no wildcards.
check "aiops: RBAC verbs are get/list/watch only, no wildcards, no secrets" bash -c '
  verbs=$(yq -N "select(.kind == \"ClusterRole\" or .kind == \"Role\") | .rules[].verbs[]" k8s/platform/aiops-agent/rbac.yaml | sort -u | tr "\n" " ")
  echo "verbs: $verbs"
  [ -z "$(echo $verbs | tr " " "\n" | grep -vE "^(get|list|watch)$")" ] &&
    ! yq -N "select(.kind == \"ClusterRole\" or .kind == \"Role\") | .rules[] | (.apiGroups[], .resources[])" k8s/platform/aiops-agent/rbac.yaml | grep -qxE "\*|secrets|pods/exec|pods/attach|pods/portforward|pods/proxy|serviceaccounts/token"'
check "aiops: Alertmanager receiver and route are in kps values (first route, continue)" bash -c '
  f=k8s/platform/kps-values.yaml.tftpl
  grep -q "^      - name: aiops-agent$" $f && grep -q "credentials_file: /etc/alertmanager/secrets/alertmanager-secrets/aiops-webhook-token" $f &&
  [ "$(yq ".alertmanager.config.route.routes[0].receiver" "$WORK/kps-values.yaml")" = aiops-agent ] &&
  [ "$(yq ".alertmanager.config.route.routes[0].continue" "$WORK/kps-values.yaml")" = true ]'
if command -v python3 >/dev/null && python3 -c "import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)"; then
  check "aiops: agent unit tests (pytest, in a throw-away venv)" bash -c '
    v="$(mktemp -d)" && python3 -m venv "$v" && "$v/bin/pip" -q install "./agent[test]" &&
    (cd agent && "$v/bin/python" -m pytest -q -p no:cacheprovider && "$v/bin/python" -m ruff check src tests); rc=$?; rm -rf "$v"; exit $rc'
else
  echo "SKIP  aiops: agent unit tests (needs python3 >= 3.11; run them where the image is built)"
fi

summary
