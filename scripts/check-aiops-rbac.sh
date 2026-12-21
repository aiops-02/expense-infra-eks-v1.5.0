#!/usr/bin/env bash
# Proves the AIOps agent is read-only (docs/aiops-agent.md §5, §10.2). Run from the laptop with the
# admin credentials Terraform uses (kubectl impersonation + IAM read), after `terraform apply`:
#   scripts/check-aiops-rbac.sh            Kubernetes RBAC + IAM policy simulation + Access Analyzer
#   scripts/check-aiops-rbac.sh --k8s-only Kubernetes RBAC only (e.g. from the workstation)
# Exit code 0 only if every check passed.
set -uo pipefail

SA=system:serviceaccount:monitoring:aiops-agent
REGION="${AWS_REGION:-us-east-1}"
ROLE="${AIOPS_ROLE_NAME:-expense-eks-aiops-agent}"
API="${AIOPS_BEDROCK_API:-runtime}"      # bedrock_api in terraform.tfvars
MODEL="${AIOPS_MODEL:-global.anthropic.claude-sonnet-5-5}"
FALLBACK="${AIOPS_FALLBACK_MODEL:-}" # set it if bedrock_fallback_model_id is set
FAILED=()
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; FAILED+=("$1"); }

# can <expected yes|no> <kubectl auth can-i args...>
can() {
  local want="$1" got
  shift
  got="$(kubectl auth can-i "$@" --as="$SA" 2>/dev/null | tr -d '\r')"
  if [ "$got" = "$want" ]; then pass "can-i $* = $got"; else fail "can-i $* = ${got:-error} (want $want)"; fi
}

echo "==> Kubernetes RBAC of $SA"
for v in create update patch delete deletecollection; do
  for r in pods deployments statefulsets configmaps secrets services nodes events persistentvolumeclaims \
    prometheusrules.monitoring.coreos.com alertmanagerconfigs.monitoring.coreos.com; do
    can no "$v" "$r" -A
  done
done
can no get secrets -A
can no list secrets -n monitoring
can no watch secrets -n expense
can no create pods/exec -n expense
can no create pods/attach -n expense
can no create pods/portforward -n expense
can no get pods/proxy -n expense
can no get services/proxy -n monitoring
can no get nodes/proxy
can no create serviceaccounts/token -n monitoring
can no impersonate users
can no impersonate serviceaccounts
can no bind clusterroles
can no escalate clusterroles
can no create tokenreviews
can no create subjectaccessreviews
can no get configmaps -n kube-system
can no create silences.monitoring.coreos.com -A
can yes get pods/log -n expense
can yes list events -A
can yes list events.events.k8s.io -A
can yes list pods.metrics.k8s.io -A
can yes get configmaps -n expense
can yes list prometheusrules.monitoring.coreos.com -A

# Every verb the SA has, in every namespace it can see, must be get, list or watch.
bad="$(for ns in expense monitoring kube-system default; do
  kubectl auth can-i --list --as="$SA" -n "$ns" 2>/dev/null | tail -n +2 |
    awk '{print $NF}' | tr -d '[]' | tr ' ' '\n'
done | grep -v '^$' | sort -u | grep -vE '^(get|list|watch)$' || true)"
if [ -z "$bad" ]; then pass "every verb is get/list/watch"; else fail "verbs other than get/list/watch: $bad"; fi

if [ "${1:-}" != --k8s-only ]; then
  echo
  echo "==> IAM role $ROLE"
  ACCOUNT="$(aws sts get-caller-identity --query Account --output text)" || { fail "aws sts get-caller-identity"; ACCOUNT=""; }
  ROLE_ARN="arn:aws:iam::$ACCOUNT:role/$ROLE"
  PROJECT="arn:aws:bedrock-mantle:$REGION:$ACCOUNT:project/default"

  # sim <allowed|implicitDeny> <action> <resource> [model]
  sim() {
    local want="$1" action="$2" res="$3" model="${4:-}" ctx=() got
    [ -n "$model" ] && ctx=(--context-entries "ContextKeyName=bedrock-mantle:Model,ContextKeyValues=$model,ContextKeyType=string")
    got="$(aws iam simulate-principal-policy --policy-source-arn "$ROLE_ARN" --action-names "$action" \
      --resource-arns "$res" "${ctx[@]}" --query 'EvaluationResults[0].EvalDecision' --output text 2>&1 | tr -d '\r')"
    if [ "$got" = "$want" ]; then pass "iam $action ${model:+($model) }= $got"; else fail "iam $action ${model:+($model) }= $got (want $want)"; fi
  }
  if [ "$API" = mantle ]; then
    sim allowed bedrock-mantle:CreateInference "$PROJECT" "$MODEL"
    [ -n "$FALLBACK" ] && sim allowed bedrock-mantle:CreateInference "$PROJECT" "$FALLBACK"
    sim implicitDeny bedrock-mantle:CreateInference "$PROJECT" anthropic.claude-opus-5-5
  else
    # simp <allowed|implicitDeny> <action> <resource> [inference profile ARN]
    simp() {
      local want="$1" action="$2" res="$3" prof="${4:-}" ctx=() got
      [ -n "$prof" ] && ctx=(--context-entries "ContextKeyName=bedrock:InferenceProfileArn,ContextKeyValues=$prof,ContextKeyType=string")
      got="$(aws iam simulate-principal-policy --policy-source-arn "$ROLE_ARN" --action-names "$action" \
        --resource-arns "$res" "${ctx[@]}" --query 'EvaluationResults[0].EvalDecision' --output text 2>&1 | tr -d '\r')"
      if [ "$got" = "$want" ]; then pass "iam $action ${res##*/}${prof:+ via profile} = $got"; else fail "iam $action ${res##*/}${prof:+ via profile} = $got (want $want)"; fi
    }
    PROF="arn:aws:bedrock:$REGION:$ACCOUNT:inference-profile/$MODEL"
    BASE="${MODEL#*.}"   # global.anthropic.x -> anthropic.x
    simp allowed bedrock:InvokeModelWithResponseStream "$PROF"
    simp allowed bedrock:InvokeModel "arn:aws:bedrock:::foundation-model/$BASE" "$PROF"
    simp implicitDeny bedrock:InvokeModel "arn:aws:bedrock:$REGION::foundation-model/$BASE"   # not directly
    simp implicitDeny bedrock:InvokeModel "arn:aws:bedrock:$REGION:$ACCOUNT:inference-profile/global.anthropic.claude-opus-5-5"
  fi
  sim implicitDeny bedrock-mantle:CallWithBearerToken "$PROJECT"
  sim implicitDeny bedrock:CallWithBearerToken "*"
  sim implicitDeny s3:GetObject "arn:aws:s3:::any-bucket/any-key"
  sim implicitDeny ec2:TerminateInstances "*"
  sim implicitDeny cloudwatch:PutMetricData "*"
  sim implicitDeny elasticloadbalancing:DeregisterTargets "*"
  sim allowed cloudwatch:GetMetricData "*"
  sim allowed elasticloadbalancing:DescribeTargetHealth "*"

  # IAM Access Analyzer: no errors or security warnings in the inline policy.
  policy="$(aws iam get-role-policy --role-name "$ROLE" --policy-name aiops-agent-read-and-inference \
    --query PolicyDocument --output json 2>/dev/null)"
  if [ -n "$policy" ]; then
    findings="$(aws accessanalyzer validate-policy --region "$REGION" --policy-type IDENTITY_POLICY \
      --policy-document "$policy" --query 'findings[?findingType==`ERROR` || findingType==`SECURITY_WARNING`].[findingType,issueCode]' \
      --output text 2>&1)"
    if [ -z "$findings" ]; then pass "access analyzer: no errors or security warnings"; else fail "access analyzer: $findings"; fi
  else
    fail "read inline policy aiops-agent-read-and-inference"
  fi
fi

echo
if [ ${#FAILED[@]} -eq 0 ]; then
  echo "ALL PASSED"
else
  echo "${#FAILED[@]} FAILED:"
  printf '  %s\n' "${FAILED[@]}"
  exit 1
fi
