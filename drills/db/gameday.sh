#!/usr/bin/env bash
# Game day (D19): break ONE thing at random, say nothing about it. Find it with the signals.
#
#   drills/db/gameday.sh            pick and apply a drill; prints only "Something is wrong. Start the clock."
#   drills/db/gameday.sh --reveal   which one it was (from /tmp/gameday.answer)
#   drills/db/gameday.sh --undo     undo it
#
# Pool: D01 D03 D04 D06 D07 D09 D10 D13 D15, plus traces T4 T6. Fill in gameday-worksheet.md while
# you work: first signal, alert, evidence (metric / log / trace), root cause, owner, fix, times.
# Run from the workstation, repo root or anywhere (paths are relative to this script).
set -uo pipefail
cd "$(dirname "$0")"
ANSWER=/tmp/gameday.answer
T=../traces/netem.sh
q() { "$@" >/dev/null 2>&1; }

backend_pod() { kubectl -n expense get pods -l app.kubernetes.io/name=backend -o jsonpath='{.items[0].metadata.name}'; }
frontend_pod() { kubectl -n expense get pods -l app.kubernetes.io/name=frontend -o jsonpath='{.items[0].metadata.name}'; }
bg() { nohup "$@" >/tmp/gameday.bg.log 2>&1 & echo $! >>/tmp/gameday.pids; }

apply() {
  case "$1" in
    D01) q ./mysql-shell.sh -e "SET GLOBAL max_connections = 10"; q kubectl apply -f connections-hog.yaml ;;
    D03) q kubectl apply -f seed.yaml; q kubectl -n expense wait --for=condition=complete job/drill-db-seed --timeout=300s
         q ./mysql-shell.sh -e "ALTER TABLE expenses ALTER INDEX idx_expenses_user_date INVISIBLE"; bg ./app-as-drill-user.sh list 600 ;;
    D04) q kubectl apply -f seed.yaml; q kubectl -n expense wait --for=condition=complete job/drill-db-seed --timeout=300s
         bg ./mysql-shell.sh -e "SELECT e.id INTO @row FROM expenses e JOIN users u ON u.id = e.user_id WHERE u.email = 'drill-user@lab.local' ORDER BY e.expense_date DESC, e.id DESC LIMIT 1; BEGIN; UPDATE expenses SET amount = amount WHERE id = @row; DO SLEEP(900); ROLLBACK;"
         sleep 5; bg ./app-as-drill-user.sh update 200 ;;
    D06) q kubectl -n expense set env deploy/backend DB_POOL_SIZE=2; q kubectl -n expense rollout status deploy/backend
         q kubectl apply -f ../../k8s/expense/loadtest/k6-spike.yaml ;;
    D07) q ./debug-endpoints.sh on; bg ./drill-curl.sh "/api/debug/leak?count=1" 12 POST 30 ;;
    D09) q ./debug-endpoints.sh on; bg ./drill-curl.sh "/api/debug/slow-query?seconds=2" 300 GET 3 ;;
    D10) q ./debug-endpoints.sh on; bg ./drill-curl.sh "/api/debug/n-plus-one?n=150" 300 GET 2 ;;
    D13) q kubectl apply -f seed.yaml; q kubectl -n expense wait --for=condition=complete job/drill-db-seed --timeout=300s
         q ./mysql-shell.sh -e "SET GLOBAL innodb_buffer_pool_size = 5*1024*1024"; bg ./app-as-drill-user.sh list 600 ;;
    D15) q $T expense mysql-0 loss=100% ;;
    T4) q $T expense mysql-0 30 ;;
    T6) q $T expense "$(frontend_pod)" 40 "$(kubectl -n expense get svc backend -o jsonpath='{.spec.clusterIP}')" ;;
  esac
}

undo() {
  [ -s /tmp/gameday.pids ] && xargs -r kill <"/tmp/gameday.pids" 2>/dev/null; rm -f /tmp/gameday.pids
  kubectl -n expense delete pod,job,deploy -l drill=true --ignore-not-found --wait=false >/dev/null
  case "$1" in
    D04) for id in $(./mysql-shell.sh -N -e "SELECT id FROM information_schema.processlist WHERE info LIKE 'DO SLEEP(%'"); do
           ./mysql-shell.sh -e "KILL $id"; done ;;   # the open transaction ends with its session
    D06) kubectl -n expense set env deploy/backend DB_POOL_SIZE=10 ;;
    D07) kubectl -n expense rollout restart deploy/backend; ./debug-endpoints.sh off ;;
    D09 | D10) ./debug-endpoints.sh off ;;
    D15 | T4) $T --clear expense mysql-0 ;;
    T6) $T --clear expense "$(frontend_pod)" ;;
  esac
  ./restore-mysql.sh
  echo "undone: $1 (seeded data stays: kubectl apply -f drills/db/unseed.yaml)"
}

case "${1:-}" in
  --reveal) cat "$ANSWER" 2>/dev/null || echo "no game day running" ;;
  --undo) a="$(awk '{print $1}' "$ANSWER" 2>/dev/null)"; [ -n "$a" ] && undo "$a" && rm -f "$ANSWER" ;;
  "")
    [ -s "$ANSWER" ] && { echo "a game day is already running (--reveal / --undo)"; exit 1; }
    POOL=(D01 D03 D04 D06 D07 D09 D10 D13 D15 T4 T6)
    PICK="${POOL[RANDOM % ${#POOL[@]}]}"
    q ./restore-mysql.sh save
    q ./reset-slow-log.sh
    echo "$PICK  (started $(date -u +%H:%M:%SZ); details: drills/db/ or drills/traces/)" >"$ANSWER"
    apply "$PICK"
    echo "Something is wrong. Start the clock."
    ;;
  *) echo "usage: $0 [--reveal|--undo]" >&2; exit 2 ;;
esac
