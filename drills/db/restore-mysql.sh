#!/usr/bin/env bash
# Save / restore the MySQL globals the drills change (SET GLOBAL does not survive a restart,
# but a drill should leave the server as it found it).
#
#   drills/db/restore-mysql.sh save      before a drill: writes the current values to /tmp
#   drills/db/restore-mysql.sh           after it: sets them back (and the index of D03 visible)
set -euo pipefail
cd "$(dirname "$0")"
SAVED=/tmp/drill-mysql-globals.sql
VARS="max_connections innodb_buffer_pool_size long_query_time innodb_lock_wait_timeout"

if [ "${1:-}" = save ]; then
  for v in $VARS; do
    val="$(./mysql-shell.sh -N -e "SELECT @@GLOBAL.$v")"
    echo "SET GLOBAL $v = $val;"
  done >"$SAVED"
  echo "saved to $SAVED:"; cat "$SAVED"
  exit 0
fi

if [ -s "$SAVED" ]; then
  echo "restoring from $SAVED"
  ./mysql-shell.sh <"$SAVED"
else
  # The values of mysql-config (zz-lab.cnf: buffer pool 256M = 268435456) and the MySQL 8.4 defaults.
  echo "no $SAVED: restoring the lab defaults"
  ./mysql-shell.sh -e "SET GLOBAL max_connections = 50; SET GLOBAL innodb_buffer_pool_size = 268435456;
    SET GLOBAL long_query_time = 0.5; SET GLOBAL innodb_lock_wait_timeout = 50;"
fi
./mysql-shell.sh -e "ALTER TABLE expenses ALTER INDEX idx_expenses_user_date VISIBLE;" 2>/dev/null || true
./mysql-shell.sh -e "SELECT @@max_connections, @@innodb_buffer_pool_size, @@long_query_time, @@innodb_lock_wait_timeout;"
