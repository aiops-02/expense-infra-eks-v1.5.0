#!/usr/bin/env bash
# Add network delay or loss to ONE pod, from inside its network namespace (drills T4, T6, D15).
#
#   drills/traces/netem.sh <namespace> <pod> <delay-ms> [<dst-ip>]       e.g. expense mysql-0 30
#   drills/traces/netem.sh <namespace> <pod> loss=<N>% [<dst-ip>]        e.g. expense mysql-0 loss=100%
#   drills/traces/netem.sh --clear <namespace> <pod>
#
# How: kubectl debug adds an EPHEMERAL container (nicolaka/netshoot, profile netadmin = NET_ADMIN)
# to the pod. All containers of a pod share one network namespace, so its `tc` changes the pod's
# eth0 for every container. netem acts on OUTGOING packets: on mysql-0 that delays MySQL's answers.
# With <dst-ip> only packets to that address are affected (a prio qdisc + u32 filter).
#
# Notes: ephemeral containers stay in the pod spec (kubectl describe pod shows them, finished);
# --clear removes the qdisc; deleting the pod cleans up everything.
# Needs the sch_netem kernel module on the node: run drills/traces/check-netem.sh once first (OK or
# MISSING per node). If tc says "Specified qdisc kind is unknown", the node's kernel doesn't have it:
# stop. On Amazon Linux 2023 it is in the package kernel-modules-extra, which EKS nodes don't install
# (fix: drills/README.md, "Traces").
set -euo pipefail
IMAGE=nicolaka/netshoot:v0.13

run_tc() { # <namespace> <pod> <shell script>
  kubectl -n "$1" debug "$2" --image="$IMAGE" --profile=netadmin --attach=true --quiet -- sh -c "$3" 2>&1 |
    tee /tmp/netem.out
  if grep -q "qdisc kind is unknown" /tmp/netem.out; then
    echo "STOP: sch_netem is not available on this node's kernel (see the header of this script)." >&2
    exit 1
  fi
}

if [ "${1:-}" = --clear ]; then
  NS="${2:?namespace}"; POD="${3:?pod}"
  run_tc "$NS" "$POD" 'tc qdisc del dev eth0 root 2>/dev/null; tc qdisc show dev eth0'
  echo "cleared: $NS/$POD"
  exit 0
fi

NS="${1:?usage: $0 <namespace> <pod> <delay-ms|loss=N%> [<dst-ip>] | --clear <namespace> <pod>}"
POD="${2:?pod}"
WHAT="${3:?delay in ms or loss=N%}"
DST="${4:-}"
case "$WHAT" in
  loss=*) NETEM="loss ${WHAT#loss=}" ;;
  *[!0-9]*) echo "delay must be a number of ms, or loss=N%" >&2; exit 2 ;;
  *) NETEM="delay ${WHAT}ms" ;;
esac

if [ -z "$DST" ]; then
  SCRIPT="tc qdisc replace dev eth0 root netem $NETEM && tc qdisc show dev eth0"
else
  # band 4 gets the netem; the filter sends only packets to DST there, everything else uses band 1
  SCRIPT="tc qdisc del dev eth0 root 2>/dev/null
    tc qdisc add dev eth0 root handle 1: prio bands 4 priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 &&
    tc qdisc add dev eth0 parent 1:4 handle 40: netem $NETEM &&
    tc filter add dev eth0 parent 1:0 protocol ip prio 1 u32 match ip dst $DST/32 flowid 1:4 &&
    tc qdisc show dev eth0 && tc filter show dev eth0"
fi
run_tc "$NS" "$POD" "$SCRIPT"
echo "applied: $NS/$POD $NETEM${DST:+ (only to $DST)}. Undo: $0 --clear $NS $POD"
