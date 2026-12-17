#!/usr/bin/env bash
# Call a backend drill endpoint N times from a short-lived pod in namespace expense (the endpoints
# are not reachable through the ALB). Needs drills/db/debug-endpoints.sh on.
#
#   drills/db/drill-curl.sh "/api/debug/slow-query?seconds=2" 20
#   drills/db/drill-curl.sh "/api/debug/leak?count=1" 10 POST 30     (one call every 30 s)
#   drills/db/drill-curl.sh "/api/debug/release" 1 POST
#
# Every /api/debug/* route needs the header X-Debug-Token. The pod gets it as the env variable
# DEBUG_TOKEN straight from Secret mysql-credentials (secretKeyRef in --overrides): the token is never
# typed, printed or put on a command line. Without it the backend answers 401.
set -euo pipefail
PATH_Q="${1:?usage: $0 <path?query> [count] [GET|POST] [pause seconds]}"
COUNT="${2:-1}"
METHOD="${3:-GET}"
PAUSE="${4:-0}"
NAME="drill-curl-$$"
IMAGE=curlimages/curl:8.11.1

# Strategic merge: kubectl run builds the container (image, command); this adds only its env.
OVERRIDES=$(cat <<EOF
{"spec":{"containers":[{"name":"$NAME","env":[{"name":"DEBUG_TOKEN","valueFrom":{"secretKeyRef":{"name":"mysql-credentials","key":"DEBUG_TOKEN"}}}]}]}}
EOF
)

kubectl -n expense run "$NAME" --rm -i --quiet --restart=Never -l drill=true \
  --image="$IMAGE" --override-type=strategic --overrides="$OVERRIDES" --command -- sh -c "
    i=0
    while [ \$i -lt $COUNT ]; do
      i=\$((i + 1))
      curl -s -o /dev/null -X $METHOD -H \"X-Debug-Token: \$DEBUG_TOKEN\" \
        -w '%{http_code} %{time_total}s  server-timing: %header{server-timing}\n' 'http://backend:8080$PATH_Q'
      [ $PAUSE -gt 0 ] && sleep $PAUSE
    done"
