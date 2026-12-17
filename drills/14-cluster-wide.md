# Drill 14: the same failure in 3 namespaces at once

One team's crash loop is that team's problem. The same failure in many namespaces at the same
time points at something shared (a node, the registry, DNS, a quota): the platform team declares
an incident.

```bash
kubectl apply -f drills/01-crashloop.yaml         # expense    (owned by expense)
kubectl apply -f drills/13-unowned-namespace.yaml # sandbox-a  (no owner)
kubectl apply -f drills/14-sandbox-b.yaml         # sandbox-b  (no owner)
```

| Expect | Where | About |
| --- | --- | --- |
| `PodCrashLooping` in expense | #expense-alerts | 1-2 min (expected, confirm live) |
| `PodCrashLooping` in sandbox-a and sandbox-b, `NamespaceWithoutOwner` ×2 | #platform-alerts | 1-2 min (expected, confirm live) |
| `ClusterWideImpact` (critical), title `[INCIDENT] [FIRING] ClusterWideImpact` | #platform-alerts + e-mail to `alert_email_platform` | +1-2 min after the 3rd namespace |

Each owner still gets its own alert: the expense team is not told about the sandboxes, and the
platform is not paged for the expense pod. Only the incident is cluster-wide.

Watch: Grafana → Platform → Pod health → "Firing by team" and "Firing alerts".

Restore:

```bash
kubectl delete -f drills/14-sandbox-b.yaml -f drills/13-unowned-namespace.yaml -f drills/01-crashloop.yaml
```

`ClusterWideImpact` resolves as soon as fewer than 3 namespaces have failing pods.
