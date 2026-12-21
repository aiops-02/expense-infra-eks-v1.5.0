#!/usr/bin/env bash
# Cleanup BEFORE `terraform destroy`, so the destroy runs through in one go. Run it from the laptop (where the
# Terraform state is), with kubectl pointing at the cluster:
#   scripts/pre-destroy.sh            then:  cd terraform && terraform destroy
# Steps (each one is safe to run again):
#   1. Copy the AIOps agent's incident files out (its PVC is deleted by the destroy).
#   2. Delete the drills (manifests in drills/).
#   3. Delete the 5 TargetGroupBindings while the AWS Load Balancer Controller still runs, so it deregisters the
#      pods and releases the finalizers (a binding stuck on its finalizer is what used to stop the destroy).
#      A binding still there after 5 minutes gets its finalizer removed.
#   4. Drop the agent's Grafana service account + token from the Terraform state. Without the grafana binding,
#      Grafana's public URL answers 503 and Terraform could not read them (the destroy would fail at refresh).
#      They live in Grafana's own database, which the destroy deletes anyway.
set -uo pipefail
cd "$(dirname "$0")/.."
export MSYS_NO_PATHCONV=1  # Git Bash on Windows: keep /data/... paths as they are

step() { echo; echo "==> $*"; }

step "1/4 Save the agent's incidents"
if kubectl -n monitoring get deploy aiops-agent >/dev/null 2>&1; then
  bash scripts/get-incidents.sh || echo "   (could not copy the incidents; continuing)"
else
  echo "   agent not running: nothing to save"
fi

step "2/4 Delete drills"
for f in drills/*.yaml drills/db/*.yaml; do
  [ -f "$f" ] && kubectl delete -f "$f" --ignore-not-found --wait=false >/dev/null 2>&1
done
kubectl get deploy,sts,job -A --no-headers 2>/dev/null | grep -i drill || echo "   no drill workloads left"

step "3/4 Delete the TargetGroupBindings (the LB controller deregisters the pods)"
bindings=(expense/frontend expense/frontend-api monitoring/alertmanager monitoring/grafana monitoring/prometheus)
for b in "${bindings[@]}"; do
  kubectl -n "${b%%/*}" delete targetgroupbinding "${b##*/}" --ignore-not-found --wait=false >/dev/null 2>&1
done
for _ in $(seq 1 30); do  # up to 5 minutes
  left="$(kubectl get targetgroupbindings -A --no-headers 2>/dev/null | wc -l)"
  [ "$left" -eq 0 ] && break
  sleep 10
done
if [ "$(kubectl get targetgroupbindings -A --no-headers 2>/dev/null | wc -l)" -ne 0 ]; then
  echo "   still there after 5 min; LB controller log (save it):"
  kubectl -n kube-system logs deploy/aws-load-balancer-controller --tail=30 2>&1 | sed 's/^/   /'
  kubectl get targetgroupbindings -A --no-headers 2>/dev/null | while read -r ns name _; do
    echo "   removing the finalizer of $ns/$name"
    kubectl -n "$ns" patch targetgroupbinding "$name" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null
  done
fi
kubectl get targetgroupbindings -A 2>&1 | sed 's/^/   /'

step "4/4 Drop the agent's Grafana service account from the Terraform state"
for r in 'grafana_service_account_token.aiops_agent[0]' 'grafana_service_account.aiops_agent[0]'; do
  if terraform -chdir=terraform state list 2>/dev/null | grep -qxF "$r"; then
    terraform -chdir=terraform state rm "$r"
  fi
done
echo "   done"

echo
echo "Cleanup finished. Now:"
echo "  cd terraform && terraform plan -destroy -out destroy.tfplan && terraform apply destroy.tfplan"
