# T5: The database itself is slow

**Owner:** expense (their database)

## Do

```bash
k6 run -e DOMAIN=$DOMAIN load/journey.js &
drills/db/mysql-shell.sh -e "LOCK TABLES expenses WRITE; DO SLEEP(90); UNLOCK TABLES;"
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| MySQL server time jumps (statements wait for the table lock) | Expense / MySQL, Request journey | |
| network gap flat | Request journey: backend->MySQL | |
| alert | `BackendDBTimeHigh` -> **#expense-alerts**; no `DBNetworkGapHigh` | after ~2-3 min of slowness (expected, confirm live): repeat the lock if needed |

## Explain

Compare with T4: here MySQL's own clock says it is slow.

## Undo

The lock ends after 90 s by itself.
