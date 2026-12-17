# Everything the PLATFORM team runs inside the cluster, applied in the same
# `terraform apply` that builds the cluster: namespaces and their owners, alerting
# Secrets, kube-prometheus-stack, blackbox exporter, generic pod-health rules, the
# target group bindings of the monitoring UIs and the platform dashboards.
# Logs (Loki, Alloy, their S3 bucket, pipeline alerts): logging.tf.
# Traces (Tempo, its S3 bucket, pipeline alerts): tracing.tf. Grafana -> CloudWatch: cloudwatch.tf.
# The expense team's objects: k8s-expense.tf. The YAML itself: ../k8s/.
#
# Pattern for a YAML file (one data source + one resource per file, so depends_on
# can order them):
#   data "kubectl_file_documents" splits the file into documents, keyed by self-link
#   (stable keys: apiVersion/kind/namespace/name); resource "kubectl_manifest" applies
#   each document (server-side apply). No cluster access and no CRDs needed at plan time.
#   .tftpl files go through templatefile() first. The data sources have NO depends_on:
#   that would defer them to apply time and make the for_each keys unknown at plan.
#
# Order, each step depends on the one before:
#   1 namespaces + owners   2 Secrets   3 kps   4 blackbox, Loki, Alloy (logging.tf), Tempo (tracing.tf)
#   5 the expense app (k8s-expense.tf)   6 rules, monitors, routing, TGBs   7 dashboards
# `terraform destroy` runs it backwards: our objects (TGBs deregister while the LB
# controller, its IAM access and the target groups still exist) -> Helm releases ->
# namespaces (PVCs and their EBS volumes go while the EBS CSI driver still runs) ->
# LB controller, workstation -> cluster.

locals {
  k8s_dir = "${path.module}/../k8s"
}

# ---- Destroy safety net -------------------------------------------------------
# Deleting a namespace returns once its PVCs are gone, but the EBS CSI driver deletes
# the volumes behind them a few seconds later. On destroy this waits before the
# cluster (and the driver) go, so no EBS volume is left behind. Nothing happens on apply.
resource "time_sleep" "volume_cleanup" {
  destroy_duration = "60s"

  depends_on = [module.eks, kubernetes_storage_class_v1.gp3]
}

# ---- Step 1: namespaces and their owners (label team) -------------------------

data "kubectl_file_documents" "namespaces" {
  content = file("${local.k8s_dir}/platform/namespaces.yaml")
}

resource "kubectl_manifest" "namespaces" {
  for_each = data.kubectl_file_documents.namespaces.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true # destroy: wait until the namespace and everything in it is gone

  depends_on = [
    module.eks,
    helm_release.lb_controller, # TGB finalizers need it until every namespace is gone
    kubernetes_storage_class_v1.gp3,
    time_sleep.volume_cleanup,
    # Destroy: keep the workstation (and its SSH rule and cluster access) until every namespace
    # is gone, so a stuck finalizer can be removed from it (README "Destroy"). No kubectl is
    # needed on the laptop. Cost on apply: the namespaces wait for the instance to be running
    # (it starts right after the LB controller; about a minute).
    aws_instance.workstation,
    aws_vpc_security_group_ingress_rule.workstation_ssh,
    aws_vpc_security_group_egress_rule.workstation_all,
  ]
}

# kube-system exists already (EKS): only add the owner label.
resource "kubernetes_labels" "kube_system_team" {
  api_version = "v1"
  kind        = "Namespace"

  metadata {
    name = "kube-system"
  }

  labels = {
    team = "platform"
  }

  force = true

  depends_on = [module.eks]
}

# ---- Step 2: Secrets ----------------------------------------------------------

# Real secrets, from terraform.tfvars (sensitive variables). Mounted into Alertmanager
# at /etc/alertmanager/secrets/alertmanager-secrets/ (kps values: alertmanagerSpec.secrets).
resource "kubernetes_secret_v1" "alertmanager" {
  metadata {
    name      = "alertmanager-secrets"
    namespace = "monitoring"
    labels = {
      "app.kubernetes.io/name"    = "alertmanager"
      "app.kubernetes.io/part-of" = "monitoring"
    }
  }

  # aiops-webhook-token (v1.5.0): bearer token of the aiops-agent webhook receiver (aiops-agent.tf).
  data = merge({
    "slack-webhook-url" = var.slack_webhook_platform # #platform-alerts
    "smtp-password"     = var.smtp_password
  }, var.enable_aiops_agent ? { "aiops-webhook-token" = random_password.aiops_webhook[0].result } : {})

  depends_on = [kubectl_manifest.namespaces]
}

# Lab login admin / ExpenseLab@123, committed on purpose.
data "kubectl_file_documents" "grafana_admin" {
  content = file("${local.k8s_dir}/platform/grafana-admin.yaml")
}

resource "kubectl_manifest" "grafana_admin" {
  for_each = data.kubectl_file_documents.grafana_admin.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [kubectl_manifest.namespaces]
}

# ---- Step 3: kube-prometheus-stack (CRDs, Operator, Prometheus, Alertmanager, Grafana)

resource "helm_release" "kps" {
  name       = "kps"
  namespace  = "monitoring"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  version    = var.kps_chart_version

  # Domain, region and platform e-mail come from terraform.tfvars; nothing to edit in the file.
  values = [templatefile("${local.k8s_dir}/platform/kps-values.yaml.tftpl", {
    domain               = var.domain_name
    alert_email_from     = var.alert_email_from
    alert_email_platform = var.alert_email_platform
    region               = var.aws_region         # CloudWatch datasource
    aiops_enabled        = var.enable_aiops_agent # v1.5.0: aiops-agent receiver + route
  })]

  wait    = true
  timeout = 900

  depends_on = [
    kubernetes_secret_v1.alertmanager,
    kubectl_manifest.grafana_admin,
    # Grafana's CloudWatch access (cloudwatch.tf) must exist before its pod starts: Pod Identity
    # credentials are injected at pod start.
    aws_eks_pod_identity_association.grafana_cloudwatch,
    aws_iam_role_policy.grafana_cloudwatch,
  ]
}

# ---- Step 4: blackbox exporter (the prober; the expense team owns the probe jobs)

resource "helm_release" "blackbox" {
  name       = "blackbox"
  namespace  = "monitoring"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "prometheus-blackbox-exporter"
  version    = var.blackbox_chart_version

  values = [file("${local.k8s_dir}/platform/blackbox-values.yaml")]

  wait    = true
  timeout = 600

  depends_on = [helm_release.kps] # its ServiceMonitor needs the CRD
}

# ---- Step 6: generic pod-health rules and the monitoring UIs behind the ALB ---

data "kubectl_file_documents" "pod_health_rules" {
  content = file("${local.k8s_dir}/platform/rules/pod-health.yaml")
}

resource "kubectl_manifest" "pod_health_rules" {
  for_each = data.kubectl_file_documents.pod_health_rules.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps] # CRD + admission webhook
}

data "kubectl_file_documents" "platform_tgbs" {
  content = file("${local.k8s_dir}/platform/targetgroupbindings.yaml")
}

resource "kubectl_manifest" "platform_tgbs" {
  for_each = data.kubectl_file_documents.platform_tgbs.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true # destroy: the LB controller deregisters the pods, then removes its finalizer

  # Destroy safety net: see kubectl_manifest.frontend_tgb (k8s-expense.tf).
  timeouts {
    delete = "5m"
  }

  # On destroy: the bindings go first, then the LB controller with its Pod Identity association
  # and IAM policy, and the target groups (alb.tf).
  depends_on = [
    helm_release.kps,
    helm_release.lb_controller,
    aws_eks_pod_identity_association.lb_controller,
    aws_iam_role_policy_attachment.lb_controller,
    aws_lb_target_group.route,
  ]
}

# ---- Step 7: platform dashboards (folder "Platform") --------------------------
# One ConfigMap per JSON file. The Grafana sidecar loads every ConfigMap labelled
# grafana_dashboard: "1" and files it in the folder named by grafana_folder.

resource "kubernetes_config_map_v1" "platform_dashboards" {
  for_each = fileset("${local.k8s_dir}/platform/dashboards", "*.json")

  metadata {
    name      = "dash-${trimsuffix(each.value, ".json")}"
    namespace = "monitoring"
    labels = {
      grafana_dashboard           = "1"
      "app.kubernetes.io/part-of" = "monitoring"
    }
    annotations = {
      grafana_folder = "Platform"
    }
  }

  data = {
    (each.value) = file("${local.k8s_dir}/platform/dashboards/${each.value}")
  }

  depends_on = [helm_release.kps]
}
