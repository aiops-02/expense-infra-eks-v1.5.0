# Traces, owned by the platform team: an S3 bucket for Tempo, Tempo's AWS access (Pod Identity, no
# keys), Tempo (one pod, single binary, with the metrics-generator) and the tracing pipeline's own
# ServiceMonitor and alerts. Alloy's OTLP pipeline is in k8s/platform/alloy/config.alloy (logging.tf
# installs Alloy). The pipeline dashboard is k8s/platform/dashboards/tracing-pipeline.json.
#
#   nginx (starts the trace) -> backend (continues it, mysql2 child spans)
#     -> OTLP gRPC -> Alloy on the same node (k8s.* attributes) -> Tempo (WAL on a PVC, blocks in S3, 72 h)
#     -> Grafana (Tempo datasource: search, trace view, service graph; links to Loki and back)
#   Tempo metrics-generator -> remote write -> Prometheus (span metrics, service graph, exemplars)
#
# The expense team's part (nginx otel directives, backend SDK, its latency panels and DB-time alert)
# is in k8s-expense.tf and k8s/expense/.

locals {
  # Globally unique: project + account + region. data.aws_caller_identity.current: logging.tf.
  tempo_bucket = "${var.project}-tempo-${data.aws_caller_identity.current.account_id}-${var.aws_region}"
}

# ---- S3: where Tempo keeps its blocks ----------------------------------------------------

resource "aws_s3_bucket" "tempo" {
  bucket        = local.tempo_bucket
  force_destroy = true # lab: terraform destroy empties it first

  tags = { Name = local.tempo_bucket, Tier = "monitoring" }
}

resource "aws_s3_bucket_public_access_block" "tempo" {
  bucket = aws_s3_bucket.tempo.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "tempo" {
  bucket = aws_s3_bucket.tempo.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256" # SSE-S3
    }
  }
}

# Tempo's backend scheduler/worker delete blocks after var.tempo_retention_hours (72 h). This rule is
# the safety net: whatever is still there after 30 days goes, even if Tempo never cleaned up.
resource "aws_s3_bucket_lifecycle_configuration" "tempo" {
  bucket = aws_s3_bucket.tempo.id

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

# ---- Tempo's AWS access: EKS Pod Identity (same pattern as Loki, logging.tf) --------------

resource "aws_iam_role" "tempo" {
  name               = "${var.cluster_name}-tempo"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

data "aws_iam_policy_document" "tempo_s3" {
  statement {
    sid       = "ListTheBucket"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.tempo.arn]
  }

  statement {
    sid       = "ReadWriteObjects"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.tempo.arn}/*"]
  }
}

resource "aws_iam_role_policy" "tempo_s3" {
  name   = "tempo-s3"
  role   = aws_iam_role.tempo.id
  policy = data.aws_iam_policy_document.tempo_s3.json
}

# The pods of service account monitoring/tempo get this role (serviceAccount.name in the values).
resource "aws_eks_pod_identity_association" "tempo" {
  cluster_name    = module.eks.cluster_name
  namespace       = "monitoring"
  service_account = "tempo"
  role_arn        = aws_iam_role.tempo.arn
}

# ---- Tempo ------------------------------------------------------------------------------------

resource "helm_release" "tempo" {
  name       = "tempo"
  namespace  = "monitoring"
  repository = "https://grafana-community.github.io/helm-charts"
  chart      = "tempo"
  version    = var.tempo_chart_version

  values = [templatefile("${local.k8s_dir}/platform/tempo-values.yaml.tftpl", {
    bucket    = aws_s3_bucket.tempo.bucket
    region    = var.aws_region
    retention = var.tempo_retention_hours
  })]

  wait    = true
  timeout = 600

  depends_on = [
    kubectl_manifest.namespaces,
    kubernetes_storage_class_v1.gp3,
    # The S3 access must exist before the first start, or Tempo fails its first block writes.
    aws_eks_pod_identity_association.tempo,
    aws_iam_role_policy.tempo_s3,
    aws_s3_bucket_public_access_block.tempo,
    aws_s3_bucket_server_side_encryption_configuration.tempo,
    # The metrics-generator remote-writes into kps's Prometheus.
    helm_release.kps,
  ]
}

# ---- The pipeline's own monitoring: ServiceMonitor and alerts (team platform) ----------------

data "kubectl_file_documents" "tracing_servicemonitors" {
  content = file("${local.k8s_dir}/platform/monitoring/tracing-servicemonitors.yaml")
}

resource "kubectl_manifest" "tracing_servicemonitors" {
  for_each = data.kubectl_file_documents.tracing_servicemonitors.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps] # CRD
}

data "kubectl_file_documents" "tracing_pipeline_rules" {
  content = file("${local.k8s_dir}/platform/rules/tracing-pipeline.yaml")
}

resource "kubectl_manifest" "tracing_pipeline_rules" {
  for_each = data.kubectl_file_documents.tracing_pipeline_rules.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps] # CRD + admission webhook
}

# DBNetworkGapHigh: platform-owned on purpose (the path to the database got slower, not the queries).
data "kubectl_file_documents" "latency_ownership_rules" {
  content = file("${local.k8s_dir}/platform/rules/latency-ownership.yaml")
}

resource "kubectl_manifest" "latency_ownership_rules" {
  for_each = data.kubectl_file_documents.latency_ownership_rules.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps] # CRD + admission webhook
}
