#!/usr/bin/env bash
# Use the app as drill-user (the user seed.yaml filled with ~300k expenses), from a pod in the
# cluster through the frontend Service: the same path as a browser after the ALB.
#
#   drills/db/app-as-drill-user.sh list 60        60 x GET /api/expenses (the list page), 1/s
#   drills/db/app-as-drill-user.sh update 20      20 x PUT /api/expenses/<one of its rows>
#
# drill-user's password is a lab value (drills/db/seed.yaml); in the browser: sign in with
# drill-user@lab.local / DrillUser@12345.
set -euo pipefail
MODE="${1:?usage: $0 list|update [count]}"
COUNT="${2:-30}"
kubectl -n expense run "drill-user-$$" --rm -i --quiet --restart=Never -l drill=true \
  --image=curlimages/curl:8.11.1 --command -- sh -c "
    B=http://frontend.expense.svc.cluster.local
    # The session cookie is Secure: curl won't keep it over plain http, so read it from the header.
    T=\$(curl -s -D - -o /dev/null -H 'Content-Type: application/json' \
      -d '{\"email\":\"drill-user@lab.local\",\"password\":\"DrillUser@12345\"}' \$B/api/auth/signin |
      sed -n 's/^[Ss]et-[Cc]ookie: expense_token=\([^;]*\).*/\1/p')
    [ -n \"\$T\" ] || { echo 'signin failed (seeded? drills/db/seed.yaml)'; exit 1; }
    ID=\$(curl -s -H \"Cookie: expense_token=\$T\" \"\$B/api/expenses?page=1&limit=1\" | sed -n 's/.*\"id\":\([0-9]*\).*/\1/p' | head -1)
    CAT=\$(curl -s -H \"Cookie: expense_token=\$T\" \$B/api/categories | sed -n 's/.*\"id\":\([0-9]*\).*/\1/p' | head -1)
    i=0
    while [ \$i -lt $COUNT ]; do
      i=\$((i + 1))
      if [ $MODE = update ]; then
        curl -s -o /dev/null -X PUT -H \"Cookie: expense_token=\$T\" -H 'Content-Type: application/json' \
          -d \"{\\\"amount\\\":12.5,\\\"categoryId\\\":\$CAT,\\\"expenseDate\\\":\\\"\$(date +%F)\\\",\\\"description\\\":\\\"drill update\\\"}\" \
          -w \"PUT /api/expenses/\$ID %{http_code} %{time_total}s\n\" \"\$B/api/expenses/\$ID\" &
        sleep 3
      else
        curl -s -o /dev/null -H \"Cookie: expense_token=\$T\" -w 'GET /api/expenses %{http_code} %{time_total}s\n' \"\$B/api/expenses?page=1&limit=25\"
        sleep 1
      fi
    done
    wait"
