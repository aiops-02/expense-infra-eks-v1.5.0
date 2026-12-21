#!/usr/bin/env bash
# Turn the backend's drill endpoints (/api/debug/*) on or off. Off is the default (Terraform).
#   drills/db/debug-endpoints.sh on | off
# They are only reachable from INSIDE the cluster: nginx answers /api/debug/ (any letter case) with
# 404, so the ALB never forwards them. Each also needs the header X-Debug-Token (Secret
# mysql-credentials, key DEBUG_TOKEN): drills/db/drill-curl.sh sends it. Changing the Deployment by hand is drift: terraform plan shows it until
# "off" (or terraform apply) puts it back.
set -euo pipefail
case "${1:-}" in
  on) kubectl -n expense set env deploy/backend ENABLE_DEBUG_ENDPOINTS=true ;;
  off) kubectl -n expense set env deploy/backend ENABLE_DEBUG_ENDPOINTS=false ;;
  *) echo "usage: $0 on|off" >&2; exit 2 ;;
esac
kubectl -n expense rollout status deploy/backend --timeout=180s
