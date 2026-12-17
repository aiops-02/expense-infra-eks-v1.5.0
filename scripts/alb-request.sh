#!/usr/bin/env bash
# The ALB's own view of ONE request: its three times from the ALB access log in S3.
#
#   scripts/alb-request.sh Root=1-67a1b2c3-0123456789abcdef01234567              (last 15 minutes)
#   scripts/alb-request.sh --minutes 90 Root=1-67a1b2c3-0123456789abcdef01234567 (last 90 minutes)
#   scripts/alb-request.sh --at "2026-12-14T10:32:05Z" Root=1-67a1b2c3-...       (around that time)
#
# The id: response header X-Amzn-Trace-Id (DevTools), or amzn_trace_id in the frontend's log line
# (Expense / Request journey -> One request). Run on the workstation (aws CLI, python3, GNU date).
#
# The ALB writes a gzip file about EVERY 5 MINUTES per node, one line per request: a request from
# the last minutes is not there yet. Which files are read:
#   default        the files of the last 15 minutes
#   --minutes N    the files of the last N minutes (1-2880)
#   --at TIME      the files from 5 minutes before to 15 minutes after TIME. TIME is anything GNU
#                  date -d reads; the frontend log line's time (ISO 8601 with offset) works as is. A
#                  time without a zone is the workstation's local time (UTC on the lab instance).
# Fields are parsed with python3 shlex (quoted fields contain spaces), positions from the AWS docs
# "Access log entries" for Application Load Balancers:
#   1 type  2 time  3 elb  4 client:port  5 target:port  6 request_processing_time
#   7 target_processing_time  8 response_processing_time  9 elb_status_code  10 target_status_code
#   11 received_bytes  12 sent_bytes  13 "request"  14 "user_agent"  ...  17 target_group_arn
#   18 "trace_id". Target group: expense-frontend-api for https://expense.<domain>/api/*,
#   expense-frontend for the app's other paths (pages, static files).
# -1 in a time field = the ALB couldn't reach a target, or the target closed the connection.
#
# Bucket: <project>-alb-logs-<account>-<region> (terraform output alb_logs_bucket); override with
# ALB_LOGS_BUCKET=... and AWS_REGION=... if yours differ.
set -euo pipefail

usage() {
  echo "usage: $0 [--minutes N | --at TIME] Root=1-xxxxxxxx-xxxxxxxxxxxxxxxxxxxxxxxx"
  echo "  the id: X-Amzn-Trace-Id of the request; --minutes N: look back N minutes (default 15);"
  echo "  --at TIME: the request's time, e.g. \"2026-12-14T10:32:05Z\" (files from TIME-5 to TIME+15 min)"
}

ID=""
MINUTES=""
AT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --minutes) MINUTES="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    --minutes=*) MINUTES="${1#*=}"; shift ;;
    --at) AT="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    --at=*) AT="${1#*=}"; shift ;;
    -h | --help) usage; exit 0 ;;
    Root=1-*) ID="$1"; shift ;;
    1-*) ID="Root=$1"; shift ;;
    *) usage >&2; exit 2 ;;
  esac
done
[ -n "$ID" ] || { usage >&2; exit 2; }
[ -z "$MINUTES" ] || [ -z "$AT" ] || { echo "--minutes and --at: use one of them" >&2; exit 2; }
if [ -n "$MINUTES" ]; then
  [[ "$MINUTES" =~ ^[0-9]+$ ]] && [ "$MINUTES" -ge 1 ] && [ "$MINUTES" -le 2880 ] ||
    { echo "--minutes takes a number from 1 to 2880" >&2; exit 2; }
fi
# Only the Root part is in the log line's trace_id field (it may carry ;Self=... too)
ROOT="${ID%%;*}"

command -v aws >/dev/null || { echo "aws CLI not found" >&2; exit 2; }
command -v python3 >/dev/null || { echo "python3 not found" >&2; exit 2; }

# The window, as epoch seconds (UTC)
NOW="$(date -u +%s)"
if [ -n "$AT" ]; then
  AT_S="$(date -u -d "$AT" +%s 2>/dev/null)" || { echo "--at: date can't read \"$AT\"" >&2; exit 2; }
  FROM_S=$((AT_S - 5 * 60))
  TO_S=$((AT_S + 15 * 60))
  WINDOW="around $(date -u -d "@$AT_S" '+%Y-%m-%d %H:%M') UTC"
else
  FROM_S=$((NOW - ${MINUTES:-15} * 60))
  TO_S=$NOW
  WINDOW="of the last ${MINUTES:-15} minutes"
fi
SINCE="$(date -u -d "@$FROM_S" +%Y%m%dT%H%MZ)"
UNTIL="$(date -u -d "@$TO_S" +%Y%m%dT%H%MZ)"

REGION="${AWS_REGION:-$(aws configure get region 2>/dev/null || true)}"
[ -n "$REGION" ] || REGION="$(curl -fs -m 2 -H "X-aws-ec2-metadata-token: $(curl -fs -m 2 -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')" http://169.254.169.254/latest/meta-data/placement/region || true)"
[ -n "$REGION" ] || { echo "no region: set AWS_REGION" >&2; exit 2; }
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
BUCKET="${ALB_LOGS_BUCKET:-${PROJECT:-expense}-alb-logs-$ACCOUNT-$REGION}"
PREFIX="alb/AWSLogs/$ACCOUNT/elasticloadbalancing/$REGION"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# File names end in _<end time, UTC, yyyymmddThhmmZ>_<ip>_<random>.log.gz: keep the files whose end
# time is in the window. One S3 folder per UTC day: every day the window touches.
DAYS=()
D=$FROM_S
while [ "$(date -u -d "@$D" +%Y%m%d)" -le "$(date -u -d "@$TO_S" +%Y%m%d)" ]; do
  DAYS+=("$(date -u -d "@$D" +%Y/%m/%d)")
  D=$((D + 86400))
done
for DAY in "${DAYS[@]}"; do
  # || true: aws s3 ls exits 1 for a folder with no files, and pipefail would end the script here
  { aws s3 ls "s3://$BUCKET/$PREFIX/$DAY/" 2>/dev/null || true; } | awk '{print $4}' | sed "s|^|$DAY/|"
done | sort -u | while read -r key; do
  end="$(basename "$key" | awk -F_ '{print $(NF-2)}')"
  if [[ ! "$end" < "$SINCE" && ! "$end" > "$UNTIL" ]]; then echo "$key"; fi
done >"$WORK/keys"

# Both reasons a request is not (yet) in the files read
not_there() {
  echo "  - too new: the ALB writes its log about every 5 minutes. Wait ~5 minutes and run again."
  echo "  - older than the window: look further back with --minutes N (e.g. --minutes 120), or give"
  echo "    the request's time with --at TIME (its time is in the frontend's log line)."
}

if [ ! -s "$WORK/keys" ]; then
  echo "No ALB log files $WINDOW ($SINCE - $UNTIL) in s3://$BUCKET/$PREFIX/. Either:"
  not_there
  echo "  (Or access logs are off: terraform output alb_logs_bucket.)"
  exit 1
fi
echo "Searching $(wc -l <"$WORK/keys") file(s) in s3://$BUCKET/$PREFIX/ for $ROOT ..."
while read -r key; do
  aws s3 cp --quiet "s3://$BUCKET/$PREFIX/$key" - | zcat | grep -F "\"$ROOT" || true
done <"$WORK/keys" >"$WORK/lines"

if [ ! -s "$WORK/lines" ]; then
  echo "$ROOT not found in the $(wc -l <"$WORK/keys") file(s) $WINDOW ($SINCE - $UNTIL). Either:"
  not_there
  exit 1
fi

ROOT="$ROOT" python3 - "$WORK/lines" <<'PY'
import os, shlex, sys

root = os.environ["ROOT"]
for line in open(sys.argv[1], encoding="utf-8"):
    f = shlex.split(line)
    if len(f) < 18:
        continue
    req, tgt, resp = (float(x) for x in f[5:8])
    print(f"""
time                      {f[1]}
client -> target          {f[3]} -> {f[4]}
request                   {f[12]}
ALB status / target       {f[8]} / {f[9]}
target group              {f[16]}
bytes received / sent     {f[10]} / {f[11]}   (from the client / to the client)
trace_id                  {f[17]}

request_processing_time   {req:.3f} s   (ALB: request received -> sent to the target)
target_processing_time    {tgt:.3f} s   (sent to the target -> first response byte back)
response_processing_time  {resp:.3f} s   (first byte back -> response sent to the client)
""")
    if -1 in (req, tgt, resp):
        print("-1 = the ALB couldn't reach a target, or the target closed the connection.")
        continue
    print(f"""ALB itself               = request + response processing  = {(req + resp) * 1000:.1f} ms
ALB -> frontend pod      = target_processing_time - nginx request_time       = {tgt * 1000:.1f} ms - <request_time x 1000>
                           (approximate: the ALB stops at the FIRST byte, nginx at the LAST)
nginx -> backend         = upstream_response_time - backend responseTime (from the two log lines)

The frontend's log line of this request (Grafana -> Explore -> Loki); its request_id (and
trace_id) find the backend's line and the trace:
  {{namespace="expense"}} |= "{root.split('=', 1)[1]}"
""")
PY
