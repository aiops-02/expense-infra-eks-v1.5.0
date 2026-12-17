# Everything the EXPENSE team runs inside the cluster: the app (MySQL, backend,
# frontend), its target group binding, and its own monitoring (ServiceMonitors,
# blackbox probe jobs, rules, LogQL log alerts, latency alerts, alert routing, dashboards).
# Since v1.4.0 the app is traced: nginx starts the trace, the backend continues it, both send
# OTLP to the Alloy on their node, which forwards to Tempo (tracing.tf). Namespace expense, owner label
# team: expense. Same pattern and order as k8s-platform.tf; the YAML is in ../k8s/expense/.

# ---- Step 2: Secrets ----------------------------------------------------------

# Real secrets, from terraform.tfvars. Read by the expense AlertmanagerConfig
# (k8s/expense/monitoring/alertmanagerconfig.yaml.tftpl).
resource "kubernetes_secret_v1" "alerting" {
  metadata {
    name      = "alerting-secrets"
    namespace = "expense"
    labels = {
      "app.kubernetes.io/name"    = "expense-alerting"
      "app.kubernetes.io/part-of" = "expense"
    }
  }

  data = {
    "slack-webhook-url" = var.slack_webhook_expense # #expense-alerts
    "smtp-password"     = var.smtp_password
  }

  depends_on = [kubectl_manifest.namespaces]
}

# Lab values (MySQL, JWT, exporter), committed on purpose.
data "kubectl_file_documents" "expense_secrets" {
  content = file("${local.k8s_dir}/expense/app/secrets.yaml")
}

resource "kubectl_manifest" "expense_secrets" {
  for_each = data.kubectl_file_documents.expense_secrets.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [kubectl_manifest.namespaces]
}

# ---- Step 5: the app, in order: MySQL -> backend -> frontend -> PDBs -> TGB -------
# kubectl_manifest waits for the rollout of each StatefulSet / Deployment
# (wait_for_rollout, default true), so the backend starts against a ready database.

data "kubectl_file_documents" "mysql" {
  content = file("${local.k8s_dir}/expense/app/mysql.yaml")
}

locals {
  # sha256 of mysql-config (key zz-lab.cnf), like the frontend's below: a config change rolls mysql-0.
  # Match by name: mysql.yaml has a second ConfigMap (mysql-initdb) without that key.
  mysql_config_hash = sha256(one([
    for d in values(data.kubectl_file_documents.mysql.manifests) :
    yamldecode(d).data["zz-lab.cnf"]
    if yamldecode(d).kind == "ConfigMap" && yamldecode(d).metadata.name == "mysql-config"
  ]))
}

resource "kubectl_manifest" "mysql" {
  for_each = data.kubectl_file_documents.mysql.manifests

  yaml_body         = replace(each.value, "CONFIG_HASH_SET_BY_TERRAFORM", local.mysql_config_hash)
  server_side_apply = true
  wait              = true

  depends_on = [kubectl_manifest.expense_secrets, kubernetes_storage_class_v1.gp3]
}

data "kubectl_file_documents" "backend" {
  content = file("${local.k8s_dir}/expense/app/backend.yaml")
}

resource "kubectl_manifest" "backend" {
  for_each = data.kubectl_file_documents.backend.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  # Alloy (OTLP receiver on every node) and Tempo first: spans have somewhere to go from the first
  # request. (They would only be dropped otherwise; requests are served either way.)
  depends_on = [kubectl_manifest.mysql, helm_release.alloy, helm_release.tempo]
}

data "kubectl_file_documents" "frontend" {
  content = file("${local.k8s_dir}/expense/app/frontend.yaml")
}

locals {
  # sha256 of the nginx config (ConfigMap frontend-nginx, key default.conf). It replaces the
  # placeholder annotation on the Deployment's pod template: a config change changes the pod
  # template, so the Deployment rolls by itself (subPath mounts never reload in a running pod).
  frontend_config_hash = sha256(one([
    for d in values(data.kubectl_file_documents.frontend.manifests) :
    yamldecode(d).data["default.conf"] if yamldecode(d).kind == "ConfigMap"
  ]))
}

resource "kubectl_manifest" "frontend" {
  for_each = data.kubectl_file_documents.frontend.manifests

  yaml_body         = replace(each.value, "CONFIG_HASH_SET_BY_TERRAFORM", local.frontend_config_hash)
  server_side_apply = true
  wait              = true

  # nginx's otel_exporter points at alloy.monitoring.svc.cluster.local:4317 (same reason as the backend).
  depends_on = [kubectl_manifest.backend, helm_release.alloy, helm_release.tempo]
}

data "kubectl_file_documents" "pdb" {
  content = file("${local.k8s_dir}/expense/app/pdb.yaml")
}

resource "kubectl_manifest" "pdb" {
  for_each = data.kubectl_file_documents.pdb.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [kubectl_manifest.frontend]
}

data "kubectl_file_documents" "frontend_tgb" {
  content = file("${local.k8s_dir}/expense/app/targetgroupbinding.yaml")
}

resource "kubectl_manifest" "frontend_tgb" {
  for_each = data.kubectl_file_documents.frontend_tgb.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true # destroy: the LB controller deregisters the pods, then removes its finalizer

  # Destroy safety net (README "Destroy"): stop after 5 minutes instead of hanging; the fix is
  # one kubectl command from the workstation, which Terraform keeps until the namespaces are gone.
  timeouts {
    delete = "5m"
  }

  # On destroy everything here goes AFTER this binding: the LB controller, its Pod Identity
  # association and IAM policy (without them it can't deregister the pods and remove its
  # finalizer), and the target group the binding points at.
  depends_on = [
    kubectl_manifest.pdb,
    helm_release.lb_controller,
    aws_eks_pod_identity_association.lb_controller,
    aws_iam_role_policy_attachment.lb_controller,
    aws_lb_target_group.route,
    aws_lb_target_group.path_route, # frontend-api
  ]
}

# ---- Step 6: the team's monitoring --------------------------------------------

data "kubectl_file_documents" "servicemonitors" {
  content = file("${local.k8s_dir}/expense/monitoring/servicemonitors.yaml")
}

resource "kubectl_manifest" "servicemonitors" {
  for_each = data.kubectl_file_documents.servicemonitors.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps] # CRDs
}

data "kubectl_file_documents" "expense_rules" {
  content = file("${local.k8s_dir}/expense/monitoring/rules/expense-rules.yaml")
}

resource "kubectl_manifest" "expense_rules" {
  for_each = data.kubectl_file_documents.expense_rules.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps] # CRD + admission webhook
}

# LogQL alert rules (Loki ruler): a ConfigMap labelled loki_rule: "1" in the team's own namespace.
# Loki's rules sidecar picks it up from any namespace (k8s/platform/loki-values.yaml.tftpl).
data "kubectl_file_documents" "expense_loki_rules" {
  content = file("${local.k8s_dir}/expense/monitoring/loki-rules.yaml")
}

resource "kubectl_manifest" "expense_loki_rules" {
  for_each = data.kubectl_file_documents.expense_loki_rules.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [kubectl_manifest.namespaces]
}

# Latency alerts (v1.4.0): BackendDBTimeHigh (MySQL's own time per statement). The network part of the
# DB hop is the platform's alert (DBNetworkGapHigh, k8s/platform/rules/latency-ownership.yaml).
data "kubectl_file_documents" "expense_latency_rules" {
  content = file("${local.k8s_dir}/expense/monitoring/latency-rules.yaml")
}

resource "kubectl_manifest" "expense_latency_rules" {
  for_each = data.kubectl_file_documents.expense_latency_rules.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps] # CRD + admission webhook
}

data "kubectl_file_documents" "alertmanagerconfig" {
  content = templatefile("${local.k8s_dir}/expense/monitoring/alertmanagerconfig.yaml.tftpl", {
    alert_email_expense = var.alert_email_expense
    alert_email_from    = var.alert_email_from
    domain              = var.domain_name # Grafana links in the Slack text
  })
}

resource "kubectl_manifest" "alertmanagerconfig" {
  for_each = data.kubectl_file_documents.alertmanagerconfig.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  # The Operator skips an AlertmanagerConfig whose Secret is missing.
  depends_on = [helm_release.kps, kubernetes_secret_v1.alerting]
}

data "kubectl_file_documents" "scrapeconfigs" {
  content = templatefile("${local.k8s_dir}/expense/monitoring/scrapeconfigs.yaml.tftpl", {
    domain = var.domain_name
  })
}

resource "kubectl_manifest" "scrapeconfigs" {
  for_each = data.kubectl_file_documents.scrapeconfigs.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps, helm_release.blackbox] # the prober must exist
}

# ---- Step 7: the team's dashboards (folder "Expense App", namespace expense) ----

resource "kubernetes_config_map_v1" "expense_dashboards" {
  for_each = fileset("${local.k8s_dir}/expense/dashboards", "*.json")

  metadata {
    name      = "dash-${trimsuffix(each.value, ".json")}"
    namespace = "expense"
    labels = {
      grafana_dashboard           = "1"
      "app.kubernetes.io/part-of" = "expense"
    }
    annotations = {
      grafana_folder = "Expense App"
    }
  }

  # request-journey.json reads CloudWatch for THIS stack's ALB and its two frontend target groups
  # (expense-frontend: all paths; expense-frontend-api: /api/* only). The ids change on every apply
  # and CloudWatch still lists the load balancers of earlier stacks, so the ids are written into
  # every CloudWatch query here (literal dimension values, not $variables) instead of picked from a
  # query.
  data = {
    (each.value) = replace(replace(replace(
      file("${local.k8s_dir}/expense/dashboards/${each.value}"),
      "__ALB_ARN_SUFFIX__", aws_lb.main.arn_suffix),
      "__FRONTEND_TG_ARN_SUFFIX__", aws_lb_target_group.route["frontend"].arn_suffix),
    "__FRONTEND_API_TG_ARN_SUFFIX__", aws_lb_target_group.path_route["frontend-api"].arn_suffix)
  }

  depends_on = [helm_release.kps]
}
