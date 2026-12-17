# Grafana -> CloudWatch (platform): read-only access to CloudWatch METRICS for the Grafana pods, so
# dashboards can show the ALB's own numbers (AWS/ApplicationELB: TargetResponseTime, RequestCount,
# HTTPCode_ELB_5XX_Count ...). EKS Pod Identity, no access keys: the CloudWatch datasource uses
# authType "default" (the AWS SDK chain), k8s/platform/kps-values.yaml.tftpl.
#
# The policy is Grafana's documented read-only CloudWatch METRICS policy. No CloudWatch Logs
# permissions: logs are Loki's job.

resource "aws_iam_role" "grafana_cloudwatch" {
  name               = "${var.cluster_name}-grafana-cloudwatch"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

data "aws_iam_policy_document" "grafana_cloudwatch" {
  statement {
    sid = "ReadMetricsAndAlarms"
    actions = [
      "cloudwatch:GetMetricData",
      "cloudwatch:ListMetrics",
      "cloudwatch:DescribeAlarmsForMetric",
      "cloudwatch:DescribeAlarms",
    ]
    resources = ["*"] # these actions have no resource-level permissions
  }

  statement {
    sid       = "ReadRegionsAndInstances"
    actions   = ["ec2:DescribeRegions", "ec2:DescribeTags", "ec2:DescribeInstances"]
    resources = ["*"]
  }

  statement {
    sid       = "ReadResourceTags"
    actions   = ["tag:GetResources"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "grafana_cloudwatch" {
  name   = "grafana-cloudwatch-read"
  role   = aws_iam_role.grafana_cloudwatch.id
  policy = data.aws_iam_policy_document.grafana_cloudwatch.json
}

# The pods of service account monitoring/grafana (kps values: grafana.serviceAccount.name) get this role.
# Created BEFORE kps (helm_release.kps depends on it): Pod Identity credentials are injected when a
# pod starts, so a Grafana pod that started before the association would have none until restarted.
resource "aws_eks_pod_identity_association" "grafana_cloudwatch" {
  cluster_name    = module.eks.cluster_name
  namespace       = "monitoring"
  service_account = "grafana"
  role_arn        = aws_iam_role.grafana_cloudwatch.arn
}
