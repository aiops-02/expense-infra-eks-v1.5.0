# AIOps agent (v1.5.0): everything it needs, gated by var.enable_aiops_agent.
# Spec: docs/aiops-agent.md. Least privilege: every grant below is read-only, except the four write
# paths the agent has by design: one Slack incoming webhook, commits to the incidents repo (GitHub
# token, not AWS), Bedrock model inference, and its own PVC.
#
# Order on apply:
#   IAM role + Pod Identity association, webhook token, Secret, Grafana service account
#   -> RBAC -> PVC/Deployment/Service (after kps, the association and the Secret)
#   -> NetworkPolicy -> ServiceMonitor/PrometheusRule (CRDs from kps).
# The Alertmanager side (receiver + route) is in kps-values.yaml.tftpl, its token in
# kubernetes_secret_v1.alertmanager (k8s-platform.tf).

locals {
  aiops_count = var.enable_aiops_agent ? 1 : 0

  # Grafana admin login: the same committed I want a sprint-based AI development. Okay, you can ultimately what I want is there will be a sprint dashboard running whenever there will be 3 roles: developer, tester, and then DevOps. Okay, so if there is a sprint request for developer agent should trigger, develop the code and push it to the GitHub, and whenever the code is successfully published into the main branch, a new commit comes into the main branch, then testing should trigger and it should test the test cases. Whenever the test cases are success, then DevOps agent should trigger and then deploy it into the production. Okay,lab Secret Grafana itself uses (not typed twice).
  grafana_admin = yamldecode(file("${local.k8s_dir}/platform/grafana-admin.yaml")).stringData

  # Bedrock models the agent may call: the primary and, if set, the refusal fallback.
  aiops_models = compact([var.bedrock_model_id, var.bedrock_fallback_model_id])

  # bedrock_api = runtime: the model IDs are cross-region inference profiles (global.anthropic.…). IAM needs
  # the profile itself and the foundation model behind it, the latter only when called through the profile.
  aiops_mantle       = var.bedrock_api == "mantle"
  aiops_profile_arns = [for m in local.aiops_models : "arn:${data.aws_partition.current.partition}:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:inference-profile/${m}"]
  aiops_fm_arns = flatten([for m in local.aiops_models : [
    "arn:${data.aws_partition.current.partition}:bedrock:*::foundation-model/${regex("anthropic\\..*$", m)}", # geo profiles: any region they route to
    "arn:${data.aws_partition.current.partition}:bedrock:::foundation-model/${regex("anthropic\\..*$", m)}",  # global profiles
  ]])

  aiops_secret_data = {
    "webhook-token"          = try(random_password.aiops_webhook[0].result, "")
    "slack-webhook-url"      = var.slack_webhook_aiops
    "slack-bot-token"        = var.slack_bot_token
    "github-read-token"      = var.github_read_token
    "github-incidents-token" = var.github_incidents_token
    "grafana-token"          = try(grafana_service_account_token.aiops_agent[0].key, "")
  }

  aiops_deployment = templatefile("${local.k8s_dir}/platform/aiops-agent/deployment.yaml.tftpl", {
    image              = var.aiops_agent_image
    region             = var.aws_region
    bedrock_api        = var.bedrock_api
    model_id           = var.bedrock_model_id
    fallback_model_id  = var.bedrock_fallback_model_id
    bedrock_base_url   = var.bedrock_base_url
    effort             = var.aiops_effort
    group_wait_seconds = var.aiops_group_wait_seconds
    watch_minutes      = var.aiops_watch_minutes
    max_incident_hours = var.aiops_max_incident_hours
    daily_token_budget = var.aiops_daily_token_budget
    github_org         = var.github_org
    slack_channel_id   = var.slack_channel_id
    incidents_repo     = var.incidents_repo
    github_read_repos  = jsonencode(var.github_read_repos)
    grafana_public_url = "https://${local.fqdns.grafana}"
    redact_emails      = var.aiops_redact_emails ? "true" : "false"
  })
}

# ---- AWS: IAM role for the agent's pods (EKS Pod Identity, no access keys) -----------------

resource "aws_iam_role" "aiops_agent" {
  count = local.aiops_count

  name               = "${var.cluster_name}-aiops-agent"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

data "aws_iam_policy_document" "aiops_agent" {
  # Bedrock, bedrock_api = runtime (default): invoke the listed inference profiles, nothing else. The
  # foundation model behind a profile must be allowed too, but only when the call comes through that
  # profile (condition bedrock:InferenceProfileArn), so the model cannot be called directly.
  dynamic "statement" {
    for_each = local.aiops_mantle ? [] : [1]
    content {
      sid       = "InvokeListedInferenceProfilesOnly"
      actions   = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]
      resources = local.aiops_profile_arns
    }
  }

  dynamic "statement" {
    for_each = local.aiops_mantle ? [] : [1]
    content {
      sid       = "FoundationModelOnlyThroughThoseProfiles"
      actions   = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]
      resources = local.aiops_fm_arns

      condition {
        test     = "StringEquals"
        variable = "bedrock:InferenceProfileArn"
        values   = local.aiops_profile_arns
      }
    }
  }

  # Bedrock, bedrock_api = mantle (endpoint bedrock-mantle): create inference requests, nothing else.
  # The AWS Service Authorization Reference ("Amazon Bedrock Powered by AWS Mantle", prefix bedrock-mantle)
  # defines CreateInference on resource type `project` (arn:aws:bedrock-mantle:<region>:<account>:project/<id>)
  # with the condition key bedrock-mantle:Model. So: any project of this account in this region, and
  # only the listed model IDs (monitoring/versions.md "AIOps agent").
  dynamic "statement" {
    for_each = local.aiops_mantle ? [1] : []
    content {
      sid       = "InferenceOnListedModelsOnly"
      actions   = ["bedrock-mantle:CreateInference"]
      resources = ["arn:${data.aws_partition.current.partition}:bedrock-mantle:${var.aws_region}:${data.aws_caller_identity.current.account_id}:project/*"]

      condition {
        test     = "StringEquals"
        variable = "bedrock-mantle:Model"
        values   = local.aiops_models
      }
    }
  }

  # CloudWatch metrics, read only (the ALB's numbers). These actions have no resource-level permissions.
  statement {
    sid       = "ReadMetrics"
    actions   = ["cloudwatch:GetMetricData", "cloudwatch:ListMetrics", "cloudwatch:DescribeAlarms"]
    resources = ["*"]
  }

  # ALB and target-group health (502/503 investigations). Describe* has no resource-level permissions.
  statement {
    sid = "ReadTargetHealth"
    actions = [
      "elasticloadbalancing:DescribeTargetHealth",
      "elasticloadbalancing:DescribeTargetGroups",
      "elasticloadbalancing:DescribeLoadBalancers",
    ]
    resources = ["*"]
  }
}

data "aws_partition" "current" {}

resource "aws_iam_role_policy" "aiops_agent" {
  count = local.aiops_count

  name   = "aiops-agent-read-and-inference"
  role   = aws_iam_role.aiops_agent[0].id
  policy = data.aws_iam_policy_document.aiops_agent.json
}

# Created BEFORE the Deployment: Pod Identity credentials are injected when a pod starts.
resource "aws_eks_pod_identity_association" "aiops_agent" {
  count = local.aiops_count

  cluster_name    = module.eks.cluster_name
  namespace       = "monitoring"
  service_account = "aiops-agent"
  role_arn        = aws_iam_role.aiops_agent[0].arn
}

# ---- Alertmanager -> agent bearer token -----------------------------------------------------
# The same value goes into alertmanager-secrets (key aiops-webhook-token, k8s-platform.tf) and the
# agent's Secret (key webhook-token).

resource "random_password" "aiops_webhook" {
  count = local.aiops_count

  length  = 48
  special = false
}

# ---- Grafana: a Viewer service account for dashboards and annotations ------------------------
# The grafana provider (providers.tf) talks to https://grafana.<domain> from this machine (its IP is
# in admin_cidrs), after Grafana and its target group binding exist.

resource "grafana_service_account" "aiops_agent" {
  count = local.aiops_count

  name        = "aiops-agent"
  role        = "Viewer"
  is_disabled = false

  depends_on = [helm_release.kps, kubectl_manifest.platform_tgbs, aws_route53_record.route]
}

resource "grafana_service_account_token" "aiops_agent" {
  count = local.aiops_count

  name               = "aiops-agent"
  service_account_id = grafana_service_account.aiops_agent[0].id
}

# ---- Secret aiops-agent (mounted read-only at /etc/aiops/secrets) ----------------------------
# Not hashed into the Deployment: the Grafana token is unknown until apply and the values are
# sensitive, and both would make the manifests' for_each keys unknown at plan. The agent re-reads
# each file when it uses it, and the kubelet refreshes mounted Secret files in place (about a
# minute), so a rotated token takes effect without a restart.

resource "kubernetes_secret_v1" "aiops_agent" {
  count = local.aiops_count

  metadata {
    name      = "aiops-agent"
    namespace = "monitoring"
    labels = {
      "app.kubernetes.io/name"    = "aiops-agent"
      "app.kubernetes.io/part-of" = "monitoring"
    }
  }

  data = local.aiops_secret_data

  depends_on = [kubectl_manifest.namespaces]
}

# ---- Manifests --------------------------------------------------------------------------------

data "kubectl_file_documents" "aiops_rbac" {
  content = file("${local.k8s_dir}/platform/aiops-agent/rbac.yaml")
}

resource "kubectl_manifest" "aiops_rbac" {
  for_each = var.enable_aiops_agent ? data.kubectl_file_documents.aiops_rbac.manifests : {}

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [kubectl_manifest.namespaces]
}

data "kubectl_file_documents" "aiops_deployment" {
  content = local.aiops_deployment
}

resource "kubectl_manifest" "aiops_deployment" {
  for_each = var.enable_aiops_agent ? data.kubectl_file_documents.aiops_deployment.manifests : {}

  yaml_body         = each.value
  server_side_apply = true
  # Do not wait for the rollout: /readyz is false while Bedrock is unreachable or the model is not
  # enabled, and that is by design (the Service still takes alerts). AIOpsAgentDown and
  # AIOpsBedrockNotReady report it; waiting here would only hang `terraform apply` for 10 minutes.
  wait_for_rollout = false

  depends_on = [
    helm_release.kps,
    kubectl_manifest.aiops_rbac,
    kubernetes_secret_v1.aiops_agent,
    aws_eks_pod_identity_association.aiops_agent,
    aws_iam_role_policy.aiops_agent,
  ]
}

data "kubectl_file_documents" "aiops_networkpolicy" {
  content = file("${local.k8s_dir}/platform/aiops-agent/networkpolicy.yaml")
}

resource "kubectl_manifest" "aiops_networkpolicy" {
  for_each = var.enable_aiops_agent ? data.kubectl_file_documents.aiops_networkpolicy.manifests : {}

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [kubectl_manifest.aiops_deployment]
}

data "kubectl_file_documents" "aiops_monitoring" {
  content = file("${local.k8s_dir}/platform/aiops-agent/monitoring.yaml")
}

resource "kubectl_manifest" "aiops_monitoring" {
  for_each = var.enable_aiops_agent ? data.kubectl_file_documents.aiops_monitoring.manifests : {}

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps, kubectl_manifest.aiops_deployment] # CRDs + admission webhook
}
