#!/usr/bin/env bash
# Pre-check for the drills that use netem.sh (T4, T6, D15): does every node's kernel have sch_netem?
#
#   drills/traces/check-netem.sh            prints "<node>  OK" or "<node>  MISSING" per node
#
# How: for every node the script creates its own short-lived pod netem-check-<node> (namespace
# default, nodeName = that node, privileged, hostPID, the node's root filesystem at /host, tolerates
# every taint). chroot /host runs the NODE's own modprobe, which loads sch_netem if the kernel has it
# (tc would load it the same way during a drill; it does nothing until a qdisc uses it). The pod
# prints one line RESULT=OK or RESULT=MISSING kernel=<version> and exits; the script waits until it
# has finished, reads that line from kubectl logs and deletes the pod (a trap deletes them on Ctrl-C
# or an error too; leftovers of an earlier run are deleted first).
#
# Why not "kubectl debug node/<node>" with attach: the attach output mixes API warnings (node names have
# dots, the generated pod name inherits them) and attach messages into the pod's output, so the
# RESULT line could not be found and every node printed UNKNOWN. kubectl logs gives only what the pod
# printed.
#
# MISSING: the module isn't installed on the node. On Amazon Linux 2023 the extra kernel modules
# come in the package kernel-modules-extra, which EKS nodes don't install. The fix (README of this
# folder / the class guide): install it through the node group's user data. Until then, skip
# T4, T6 and D15.
#
# UNKNOWN: the pod could not run (an image pull error, no room on the node, ...); the line shows the
# pod's phase and its last event.
#
# Exit code: 0 if every node is OK, 1 otherwise.
set -euo pipefail
IMAGE=busybox:1.36
NS=default
# Runs on the node (chroot /host). Single quotes: $(uname -r) is the node's kernel, not ours.
CHECK='if modprobe sch_netem 2>/dev/null || grep -qw sch_netem /proc/modules; then echo RESULT=OK; else echo "RESULT=MISSING kernel=$(uname -r)"; fi'

# netem-check-<node>: dots -> dashes, lowercase, at most 63 characters, no trailing dash.
pod_name() {
  local p
  p="netem-check-$(printf '%s' "$1" | tr '.' '-' | tr '[:upper:]' '[:lower:]')"
  printf '%s\n' "${p:0:63}" | sed 's/-*$//'
}

# delete_pods [--wait=false]: every netem-check-* pod in the namespace.
delete_pods() {
  kubectl -n "$NS" get pods -o name 2>/dev/null | { grep '^pod/netem-check-' || true; } |
    xargs -r kubectl -n "$NS" delete --ignore-not-found "$@" >/dev/null 2>&1 || true
}

nodes=$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
[ -n "$nodes" ] || { echo "no nodes (kubectl access?)" >&2; exit 2; }

delete_pods # leftovers of an earlier run (waits, so the names are free again)
trap 'delete_pods --wait=false' EXIT
trap 'exit 130' INT TERM # the EXIT trap still runs

# Start one pod per node first, then collect: the nodes run in parallel.
for n in $nodes; do
  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $(pod_name "$n")
  namespace: $NS
spec:
  nodeName: $n
  restartPolicy: Never
  hostPID: true
  tolerations:
    - operator: Exists
  containers:
    - name: check
      image: $IMAGE
      securityContext:
        privileged: true
      command: ["chroot", "/host", "sh", "-c", '$CHECK']
      volumeMounts:
        - name: host
          mountPath: /host
  volumes:
    - name: host
      hostPath:
        path: /
EOF
done

rc=0
for n in $nodes; do
  pod=$(pod_name "$n")
  phase=Succeeded
  if ! kubectl -n "$NS" wait "pod/$pod" --for=jsonpath='{.status.phase}'=Succeeded --timeout=90s >/dev/null 2>&1; then
    phase=$(kubectl -n "$NS" get "pod/$pod" -o jsonpath='{.status.phase}' 2>/dev/null || echo unknown)
  fi
  result=""
  if [ "$phase" = Succeeded ] || [ "$phase" = Failed ]; then
    result=$(kubectl -n "$NS" logs "pod/$pod" 2>/dev/null | grep -m1 '^RESULT=' || true)
  fi
  case "$result" in
    RESULT=OK*)
      printf '%-50s OK\n' "$n" ;;
    RESULT=MISSING*)
      printf '%-50s MISSING (%s)\n' "$n" "${result#RESULT=MISSING }"
      rc=1 ;;
    *)
      event=$(kubectl -n "$NS" get events --field-selector "involvedObject.name=$pod" --sort-by=.lastTimestamp \
        -o jsonpath='{range .items[-1:]}{.reason}: {.message}{end}' 2>/dev/null || true)
      printf '%-50s UNKNOWN: pod %s phase %s; last event: %s\n' "$n" "$pod" "${phase:-unknown}" "${event:-none}"
      rc=1 ;;
  esac
done
exit "$rc"
