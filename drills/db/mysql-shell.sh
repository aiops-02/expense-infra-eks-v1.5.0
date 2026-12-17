#!/usr/bin/env bash
# A root mysql shell in mysql-0 (database expense). The password comes from the container's own
# environment (Secret mysql-credentials): it is never typed, printed or put on a command line.
#
#   drills/db/mysql-shell.sh                       interactive
#   drills/db/mysql-shell.sh -e "SHOW PROCESSLIST"  one statement
set -euo pipefail
TTY=-i
[ -t 0 ] && TTY=-it
exec kubectl -n expense exec $TTY mysql-0 -c mysql -- \
  sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot expense "$@"' mysql "$@"
