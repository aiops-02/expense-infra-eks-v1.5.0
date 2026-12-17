# D08: Long-running queries

**Owner:** expense

## Break

```bash
for i in 1 2 3 4 5 6; do
  drills/db/mysql-shell.sh -e "SELECT SLEEP(120)" >/dev/null &
done
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| threads running 7 | Expense / MySQL -> Threads running | |
| processlist seconds by state (`user_sleep`) | Expense / MySQL -> Long-running statements | climbing |
| alerts | `MySQLThreadsRunningHigh` (1-2 min (expected, confirm live)), `MySQLLongRunningQuery` (after 60 s) | #expense-alerts |

## Explain

Find them: `drills/db/mysql-shell.sh -e "SHOW FULL PROCESSLIST"` or
`SELECT * FROM performance_schema.threads WHERE PROCESSLIST_COMMAND = 'Query'`. Stop one:
`KILL QUERY <id>` (the statement, not the connection).

## Undo

They end after 120 s, or `KILL QUERY <id>` each. `wait` for the background shells.
