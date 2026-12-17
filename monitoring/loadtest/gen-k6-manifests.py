#!/usr/bin/env python3
"""Regenerates k8s/expense/loadtest/k6-<profile>.yaml from monitoring/loadtest/expense-load.js.

Run from anywhere after changing the script (a dev step, not a deploy step):
    python3 monitoring/loadtest/gen-k6-manifests.py
then commit the four files. Target: the frontend Service inside the cluster (no domain).
"""
import os

root = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..'))
script=open(f'{root}/monitoring/loadtest/expense-load.js',encoding='utf-8').read()
assert '\t' not in script
body='\n'.join(('    '+l) if l else '' for l in script.rstrip('\n').split('\n'))
for p in ['smoke','steady','spike','mixed']:
    y=f'''# k6 load test, profile {p}. GENERATED from monitoring/loadtest/expense-load.js
# (regenerate all four files if the script changes; the ConfigMap is the same in each).
#
# Not applied by Terraform: run it by hand from the workstation (repo root):
#   kubectl apply -f k8s/expense/loadtest/k6-{p}.yaml
#   kubectl -n expense logs -f job/k6-{p}
# Rerun: kubectl -n expense delete job k6-{p}, then apply again (a finished Job is
# also deleted automatically after 10 minutes).
#
# k6 runs inside the cluster and calls the frontend Service directly
# (http://frontend.expense.svc.cluster.local: nginx, backend, MySQL; no DNS, TLS or ALB).
# Each virtual user signs up first (the API needs a session cookie), then lists and
# creates expenses.
apiVersion: v1
kind: ConfigMap
metadata:
  name: k6-script
  namespace: expense
  labels:
    app.kubernetes.io/name: k6
    app.kubernetes.io/part-of: expense
data:
  expense-load.js: |
{body}
---
apiVersion: batch/v1
kind: Job
metadata:
  name: k6-{p}
  namespace: expense
  labels:
    app.kubernetes.io/name: k6
    app.kubernetes.io/part-of: expense
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 600
  template:
    metadata:
      labels:
        app.kubernetes.io/name: k6
        app.kubernetes.io/part-of: expense
    spec:
      restartPolicy: Never
      containers:
        - name: k6
          image: grafana/k6:2.4.0
          args: [run, -e, BASE_URL=http://frontend.expense.svc.cluster.local, -e, PROFILE={p}, /scripts/expense-load.js]
          resources:
            requests: {{cpu: 100m, memory: 128Mi}}
          volumeMounts:
            - name: script
              mountPath: /scripts
              readOnly: true
      volumes:
        - name: script
          configMap:
            name: k6-script
'''
    open(f'{root}/k8s/expense/loadtest/k6-{p}.yaml','w',encoding='utf-8',newline='\n').write(y)
