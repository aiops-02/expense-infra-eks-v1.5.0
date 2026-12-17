# T4: Network delay to the database

**Owner:** platform (the path), not the app team

## Do

```bash
k6 run -e DOMAIN=$DOMAIN load/journey.js &            # traffic (source /etc/profile.d/expense.sh first)
drills/traces/netem.sh expense mysql-0 30
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| mysql2 spans +~30 ms each | Tempo | |
| MySQL server time flat, backend->MySQL segment +30 ms | Expense / Request journey | |
| exemplar on DB p99 -> trace | Request journey -> Exemplars | |
| alert | `DBNetworkGapHigh` -> **#platform-alerts** | ~3 min (expected, confirm live) |

## Explain

Same symptom as T5 (slow DB calls), different owner: the time is lost between the pods, MySQL itself is as fast as before.

## Undo

`drills/traces/netem.sh --clear expense mysql-0`
