# D04: Row lock wait

**Owner:** expense (their transactions)

Before every DB drill: `drills/db/restore-mysql.sh save` (remembers the MySQL globals) and
`drills/db/reset-slow-log.sh`. Times below are estimates: check them on your cluster and correct.

## Break

Needs the seed (D03). Terminal 1, a transaction that never commits, holding drill-user's newest expense
(the first row of the list page, the one the app will update):
```bash
drills/db/mysql-shell.sh
mysql> SELECT e.id INTO @row FROM expenses e JOIN users u ON u.id = e.user_id
    ->  WHERE u.email = 'drill-user@lab.local' ORDER BY e.expense_date DESC, e.id DESC LIMIT 1;
mysql> BEGIN;
mysql> UPDATE expenses SET amount = amount WHERE id = @row;
-- leave it open: this transaction now holds the row
```
Terminal 2, the app updates that same row every 3 s (each update waits for the lock):
```bash
drills/db/app-as-drill-user.sh update 40
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| row lock waits /s, avg wait ~50 s | Expense / MySQL -> Waits | |
| MySQL CPU | Platform / Pod health or `kubectl top pod mysql-0` | idle |
| backend `ER_LOCK_WAIT_TIMEOUT` | `{namespace="expense", container="backend"} \| json \| err_code="ER_LOCK_WAIT_TIMEOUT"` | after 50 s each |
| trace | Tempo: mysql2 UPDATE span ~50 s, then error | |
| who blocks | `drills/db/mysql-shell.sh -e "SELECT * FROM sys.innodb_lock_waits\G"` | the terminal-1 thread |
| alerts | `MySQLRowLockWaits`, `BackendDBErrors` (ER_LOCK_WAIT_TIMEOUT) | #expense-alerts, 2-3 min (expected, confirm live) |

## Explain

Locks look like a "slow database" but nothing works: CPU idle, statements waiting.
`innodb_lock_wait_timeout` (50 s) ends each wait with an error. Fix = end the blocker
(`KILL <blocking_pid>` or COMMIT/ROLLBACK), then find why it was open so long.

## Undo

Terminal 1: `ROLLBACK;` (or exit). Stop terminal 2 (Ctrl-C); `kubectl -n expense delete pod -l drill=true`.
