# D05: Deadlock

**Owner:** expense (their transaction order)

## Break

Two shells, two rows, locked in opposite order. Pick two ids first:
```bash
drills/db/mysql-shell.sh -e "SELECT id FROM expenses ORDER BY id LIMIT 2"     # e.g. 1 and 2
```
| Step | Shell A (`drills/db/mysql-shell.sh`) | Shell B (`drills/db/mysql-shell.sh`) |
| --- | --- | --- |
| 1 | `BEGIN; UPDATE expenses SET amount = amount WHERE id = 1;` | |
| 2 | | `BEGIN; UPDATE expenses SET amount = amount WHERE id = 2;` |
| 3 | `UPDATE expenses SET amount = amount WHERE id = 2;` (waits) | |
| 4 | | `UPDATE expenses SET amount = amount WHERE id = 1;` -> `ERROR 1213 ... Deadlock found` |
| 5 | (A gets its row) `COMMIT;` | `ROLLBACK;` |

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| deadlocks +1 | Expense / MySQL -> Deadlocks and table locks waited | |
| the full report | Expense / MySQL -> Error log; `{namespace="expense", container="mysql"} \|~ "(?i)deadlock"` | `Transactions deadlock detected`, both statements, `WE ROLL BACK TRANSACTION (2)` |
| alerts | `MySQLDeadlocks`, `MySQLDeadlockLogged` | #expense-alerts, ~1-2 min |

## Explain

MySQL detects the cycle at once and picks a victim (the smaller transaction); the other one goes
on. The app sees `ER_LOCK_DEADLOCK` and should retry the transaction. The report
(innodb_print_all_deadlocks, mysql-config) names both statements and the locked rows: verify the
real text of the line and correct the LogQL if needed.

## Undo

Both shells: `ROLLBACK;` / exit. Nothing else to undo.
