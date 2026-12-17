# D16: Disk filling

**Owner:** expense (the namespace owner); the platform wrote the rule

## Break

```bash
kubectl -n expense exec mysql-0 -c mysql -- df -h /var/lib/mysql     # size, used
# fill to ~90 %: e.g. 5Gi volume with 0.5G used -> 4G
kubectl -n expense exec mysql-0 -c mysql -- fallocate -l 4G /var/lib/mysql/drill-fill.bin
```

## Watch

| Signal | Where | Expected |
| --- | --- | --- |
| PVC used % | Expense / MySQL -> Data volume used %; Platform / Pod health | > 85 % |
| alerts | `PVCAlmostFull` (team expense via the namespace label) | #expense-alerts, 1-3 min (kubelet stats refresh ~1 min) (expected, confirm live) |

## Explain

Who owns disk? The platform writes the generic rule once; the namespace owner gets it. kps's KubePersistentVolumeFillingUp would wait an hour.

## Undo

`kubectl -n expense exec mysql-0 -c mysql -- rm /var/lib/mysql/drill-fill.bin`
