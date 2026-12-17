# D03: Missing index: the full loop

**Owner:** expense (their schema, their query)

Before every DB drill: `drills/db/restore-mysql.sh save` (remembers the MySQL globals) and
`drills/db/reset-slow-log.sh`. Times below are estimates: check them on your cluster and correct.

## Break

```bash
kubectl apply -f drills/db/seed.yaml && kubectl -n expense logs -f job/drill-db-seed   # ~300k rows, 1-2 min
drills/db/app-as-drill-user.sh list 30                    # baseline: note the times
drills/db/mysql-shell.sh -e "ALTER TABLE expenses ALTER INDEX idx_expenses_user_date INVISIBLE"
drills/db/app-as-drill-user.sh list 300                   # 5 minutes of the list page
```
The list query is `... WHERE e.user_id = ? ORDER BY e.expense_date DESC, e.id DESC LIMIT 25`. With
idx_expenses_user_date it reads 25 index entries; without it MySQL uses idx_expenses_user (the FK
still needs it), reads all 300k rows of drill-user and sorts them. Note: the page's
`COUNT(*)/SUM(amount)` query reads all the user's rows in both cases: compare the two digests.

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| statement server time, slow queries /s | Expense / MySQL -> Work | both up |
| top statements | Expense / MySQL -> Top 10 statements by server time | the list SELECT on top |
| slow log entry, `Rows_examined: ~300000`, `Rows_sent: 25` | Expense / MySQL -> Top slow queries | yes |
| the request's trace | slow-log line -> log details -> **TraceID (SQL)** | backend span -> long mysql2 span |
| exemplar | Expense / Request journey -> DB query p99 -> dot -> View trace | the same kind of trace |
| network gap | Expense / Request journey -> segments | backend->MySQL flat, MySQL big |
| alerts | `MySQLSlowQueriesHigh`, `MySQLSlowQueryLogged`, `BackendDBTimeHigh` | #expense-alerts, 2-3 min (expected, confirm live) |

## Explain

**Why the slow log is quiet before the drill.** `log_queries_not_using_indexes` stays ON: a full table
scan is worth seeing even when it is fast today. `min_examined_row_limit` is 1000 (mysql-config):
mysqld-exporter's own `information_schema.innodb_metrics` query reads 314 rows without an index on
every scrape and used to fill the slow log (~210 entries an hour, `MySQLSlowQueryLogged` always
firing). The list query in this drill examines ~300k rows, far above the limit. The slow-log queries
also drop `User@Host: exporter` lines, as a second guard, and MySQL's own throttle summary (`throttle:`).

**The full loop**: alert -> dashboard -> exemplar -> trace -> slow log -> `EXPLAIN` -> fix. Confirm
with `drills/db/mysql-shell.sh -e "EXPLAIN SELECT id FROM expenses WHERE user_id = <id> ORDER BY expense_date DESC, id DESC LIMIT 25"`
(type `ref`, key idx_expenses_user, `Using filesort`). `DBNetworkGapHigh` does NOT fire: MySQL is slow, not the path.

## Undo

```bash
drills/db/mysql-shell.sh -e "ALTER TABLE expenses ALTER INDEX idx_expenses_user_date VISIBLE"
drills/db/reset-slow-log.sh
# keep the seed for D04/D13, or: kubectl -n expense delete job drill-db-seed && kubectl apply -f drills/db/unseed.yaml
```
