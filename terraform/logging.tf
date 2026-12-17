# Logs, owned by the platform team: an S3 bucket for Loki, Loki's AWS access (Pod Identity, no
# keys), Loki (one pod, single binary), Alloy (one pod per node) and the logging pipeline's own
# alerts and ServiceMonitors. The pipeline dashboard is in k8s/platform/dashboards/ (folder Platform).
#
#   container stdout/stderr -> kubelet -> /var/log/pods/... on the node
#     -> Alloy (DaemonSet: list+watch pods, label, parse, batch) -> Loki (S3, 7 days)
#     -> Grafana Explore / dashboards; Loki's ruler -> the same Alertmanager, same team routing
#
# The expense team's part (its log format, its LogQL alerts, its log dashboard) is in
# k8s-expense.tf and k8s/expense/.

data "aws_caller_identity" "current" {}

locals {
  # Globally unique: project + account + region.
  loki_bucket = "${var.project}-loki-${data.aws_caller_identity.current.account_id}-${var.aws_region}"
}

# ---- S3: where Loki keeps chunks and index ----------------------------------------

resource "aws_s3_bucket" "loki" {
  bucket        = local.loki_bucket
  force_destroy = true # lab: terraform destroy empties it first

  tags = { Name = local.loki_bucket, Tier = "monitoring" }
}

resource "aws_s3_bucket_public_access_block" "loki" {
  bucket = aws_s3_bucket.loki.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "loki" {
  bucket = aws_s3_bucket.loki.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256" # SSE-S3
    }
  }
}

# Versioning stays off (the S3 default): Loki rewrites and deletes its own objects
# (compactor, retention); old versions would only cost money.

# Loki's compactor deletes logs after var.loki_retention_hours (7 days). This rule is the
# safety net: whatever is still there after 30 days goes, even if the compactor never ran.
resource "aws_s3_bucket_lifecycle_configuration" "loki" {
  bucket = aws_s3_bucket.loki.id

  rule {
    id     = "expire-after-30-days"
    status = "Enabled"

    filter {}

    expiration {
      days = 30
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

# ---- Loki's AWS access: EKS Pod Identity (same pattern as the LB controller, iam.tf) ----

resource "aws_iam_role" "loki" {
  name               = "${var.cluster_name}-loki"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

data "aws_iam_policy_document" "loki_s3" {
  statement {
    sid       = "ListTheBucket"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.loki.arn]
  }

  statement {
    sid       = "ReadWriteObjects"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.loki.arn}/*"]
  }
}

resource "aws_iam_role_policy" "loki_s3" {
  name   = "loki-s3"
  role   = aws_iam_role.loki.id
  policy = data.aws_iam_policy_document.loki_s3.json
}

# The pods of service account monitoring/loki get this role (serviceAccount.name in the values).
resource "aws_eks_pod_identity_association" "loki" {
  cluster_name    = module.eks.cluster_name
  namespace       = "monitoring"
  service_account = "loki"
  role_arn        = aws_iam_role.loki.arn
}

# ---- Loki ---------------------------------------------------------------------------

resource "helm_release" "loki" {
  name       = "loki"
  namespace  = "monitoring"
  repository = "https://grafana-community.github.io/helm-charts"
  chart      = "loki"
  version    = var.loki_chart_version

  values = [templatefile("${local.k8s_dir}/platform/loki-values.yaml.tftpl", {
    bucket    = aws_s3_bucket.loki.bucket
    region    = var.aws_region
    retention = var.loki_retention_hours
  })]

  wait    = true
  timeout = 600

  depends_on = [
    kubectl_manifest.namespaces,
    kubernetes_storage_class_v1.gp3,
    # The S3 access must exist before the first start, or Loki fails its first writes.
    aws_eks_pod_identity_association.loki,
    aws_iam_role_policy.loki_s3,
    aws_s3_bucket_public_access_block.loki,
    aws_s3_bucket_server_side_encryption_configuration.loki,
    # The ruler sends alerts to kps's Alertmanager.
    helm_release.kps,
  ]
}

# ---- Alloy: one pod per node, reads every container's log file -------------------------

resource "helm_release" "alloy" {
  name       = "alloy"
  namespace  = "monitoring"
  repository = "https://grafana.github.io/helm-charts"
  chart      = "alloy"
  version    = var.alloy_chart_version

  values = [
    file("${local.k8s_dir}/platform/alloy-values.yaml"),
    # The pipeline: a plain file (file(), not templatefile(): `$1` in it is Alloy syntax).
    yamlencode({ alloy = { configMap = { content = file("${local.k8s_dir}/platform/alloy/config.alloy") } } }),
  ]

  wait    = true
  timeout = 600

  depends_on = [helm_release.loki] # its push target
}

# ---- The pipeline's own monitoring: ServiceMonitors and alerts (team platform) ---------

data "kubectl_file_documents" "logging_servicemonitors" {
  content = file("${local.k8s_dir}/platform/monitoring/logging-servicemonitors.yaml")
}

resource "kubectl_manifest" "logging_servicemonitors" {
  for_each = data.kubectl_file_documents.logging_servicemonitors.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps] # CRD
}

data "kubectl_file_documents" "logging_pipeline_rules" {
  content = file("${local.k8s_dir}/platform/rules/logging-pipeline.yaml")
}

resource "kubectl_manifest" "logging_pipeline_rules" {
  for_each = data.kubectl_file_documents.logging_pipeline_rules.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps] # CRD + admission webhook
}
