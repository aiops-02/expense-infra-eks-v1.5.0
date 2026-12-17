# D13: Cold / small buffer pool

**Owner:** expense (their DB sizing)

Before every DB drill: `drills/db/restore-mysql.sh save` (remembers the MySQL globals) and
`drills/db/reset-slow-log.sh`. Times below are estimates: check them on your cluster and correct.

## Break

Needs the seed (D03).
```bash
drills/db/restore-mysql.sh save
drills/db/mysql-shell.sh -e "SET GLOBAL innodb_buffer_pool_size = 5*1024*1024"   # MySQL rounds up to its minimum
drills/db/app-as-drill-user.sh list 300
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| hit ratio down, disk reads /s up | Expense / MySQL -> Memory / disk | |
| server time up, slow-log entries | Expense / MySQL | |
| longer mysql2 spans | Tempo | |
| alerts | `MySQLBufferPoolHitLow` | #expense-alerts, ~2-3 min (expected, confirm live) |

## Explain

The lab's buffer pool is 256M (`mysql-config`); 5 MB is MySQL's minimum, so almost no page stays cached.
Memory saturation inside the database: same queries, now from disk (EBS). Compare with D14 (cold after a restart).

## Undo

`drills/db/restore-mysql.sh` (puts the saved size back; without a save: 256M).
