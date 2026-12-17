#!/usr/bin/env bash
# Empty the slow query log between drills. There is no rotation in the lab: the file lives on an
# emptyDir (200Mi, k8s/expense/app/mysql.yaml) until the pod is replaced.
# Truncate in place, then FLUSH SLOW LOGS so mysqld reopens it; the slow-log sidecar's tail -F
# notices the truncation and keeps following.
set -euo pipefail
kubectl -n expense exec mysql-0 -c mysql -- sh -c \
  ': > /var/log/mysql-slow/slow.log && MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -e "FLUSH SLOW LOGS"'
kubectl -n expense exec mysql-0 -c mysql -- ls -l /var/log/mysql-slow/
