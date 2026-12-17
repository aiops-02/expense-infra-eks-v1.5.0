output "cluster_name" {
  value = module.eks.cluster_name
}

output "region" {
  value = var.aws_region
}

output "update_kubeconfig_command" {
  value = "aws eks update-kubeconfig --region ${var.aws_region} --name ${module.eks.cluster_name}"
}

output "target_group_arns" {
  description = "The 4 target groups; the TargetGroupBindings find them by name (expense-<route>)."
  value       = { for k, tg in aws_lb_target_group.route : k => tg.arn }
}

output "urls" {
  value = { for k, fqdn in local.fqdns : k => "https://${fqdn}" }
}

output "alb_dns_name" {
  value = aws_lb.main.dns_name
}

output "alb_security_group_id" {
  value = aws_security_group.alb.id
}

output "node_security_group_id" {
  value = module.eks.node_security_group_id
}

output "cluster_primary_security_group_id" {
  value = module.eks.cluster_primary_security_group_id
}

output "vpc_id" {
  value = module.vpc.vpc_id
}

output "vpc_cidr" {
  value = module.vpc.vpc_cidr_block
}

# ---- Workstation (null when enable_workstation = false) ----------------------

output "workstation_public_ip" {
  value = try(aws_instance.workstation[0].public_ip, null)
}

output "workstation_ssh" {
  value = try("ssh ${var.workstation_user}@${aws_instance.workstation[0].public_ip}", null)
}

output "workstation_role_arn" {
  value = try(aws_iam_role.workstation[0].arn, null)
}

output "next_steps" {
  # try(): HCL evaluates both branches, and [0] does not exist when disabled.
  value = var.enable_workstation ? try(<<-EOT
    1. ssh ${var.workstation_user}@${aws_instance.workstation[0].public_ip}
       (first boot takes a few minutes; log: /var/log/workstation-setup.log)
    2. ws-check    # AWS CLI v2, kubectl, helm, identity ${aws_iam_role.workstation[0].name}, nodes Ready
    3. Grafana / Prometheus / Alertmanager: open them in the laptop browser (404 from the workstation)
    EOT
  , null) : <<-EOT
    Workstation disabled. From the laptop (its IP must be in admin_cidrs):
      aws eks update-kubeconfig --region ${var.aws_region} --name ${module.eks.cluster_name}
    EOT
}

# ---- In-cluster (k8s-platform.tf, k8s-expense.tf) -----------------------------

output "grafana_login" {
  description = "Lab login, committed in k8s/platform/grafana-admin.yaml."
  value       = "admin / ExpenseLab@123"
}

output "drills" {
  description = "Failure drills: applied by hand with kubectl from the workstation (drills/README.md)."
  value = var.enable_workstation ? try(
    "ssh ${var.workstation_user}@${aws_instance.workstation[0].public_ip} then: git clone ${var.repo_url} && cd ${trimsuffix(basename(var.repo_url), ".git")} && kubectl apply -f drills/01-crashloop.yaml",
    null
  ) : "From the laptop (aws eks update-kubeconfig first): kubectl apply -f drills/01-crashloop.yaml"
}

# ---- Logs (logging.tf) ----------------------------------------------------------------

output "loki_bucket" {
  description = "S3 bucket with Loki's chunks and index (emptied and deleted by terraform destroy)."
  value       = aws_s3_bucket.loki.bucket
}

output "alloy_ui_hint" {
  description = "Alloy's UI (pipeline graph, live debugging), from the workstation."
  value       = "kubectl -n monitoring port-forward ds/alloy 12345  (then http://localhost:12345; from the laptop: ssh -L 12345:localhost:12345 to the workstation first)"
}

output "alb_access_logs" {
  description = "Where the ALB writes its access logs (enable_alb_access_logs = true), or null."
  # try(): HCL evaluates both branches, and [0] does not exist when disabled.
  value = var.enable_alb_access_logs ? try("s3://${aws_s3_bucket.alb_logs[0].bucket}/alb/AWSLogs/${data.aws_caller_identity.current.account_id}/elasticloadbalancing/${var.aws_region}/", null) : null
}

# ---- Traces and the latency breakdown (tracing.tf, alb.tf, cloudwatch.tf) ---------------------

output "tempo_bucket" {
  description = "S3 bucket with Tempo's trace blocks (emptied and deleted by terraform destroy)."
  value       = aws_s3_bucket.tempo.bucket
}

output "alb_logs_bucket" {
  description = "S3 bucket with the ALB's access logs (enable_alb_access_logs), or null."
  value       = var.enable_alb_access_logs ? try(aws_s3_bucket.alb_logs[0].bucket, null) : null
}

output "alb_logs_prefix" {
  description = "Key prefix of the ALB's log files in alb_logs_bucket (then <yyyy>/<mm>/<dd>/), or null."
  value       = var.enable_alb_access_logs ? "alb/AWSLogs/${data.aws_caller_identity.current.account_id}/elasticloadbalancing/${var.aws_region}/" : null
}

output "alb_arn_suffix" {
  description = "The ALB's CloudWatch dimension LoadBalancer (app/<name>/<id>): written into the Request journey dashboard's CloudWatch queries by Terraform."
  value       = aws_lb.main.arn_suffix
}

output "frontend_tg_arn_suffix" {
  description = "The frontend target group's CloudWatch dimension TargetGroup (targetgroup/<name>/<id>): written into the Request journey dashboard's CloudWatch queries by Terraform."
  value       = aws_lb_target_group.route["frontend"].arn_suffix
}

output "frontend_api_tg_arn" {
  description = "Target group expense-frontend-api (https://<app host>/api/* only; TargetGroupBinding frontend-api). In the ALB access log lines of /api/ requests (scripts/alb-request.sh)."
  value       = aws_lb_target_group.path_route["frontend-api"].arn
}

output "frontend_api_tg_arn_suffix" {
  description = "CloudWatch dimension TargetGroup of expense-frontend-api: the Request journey's ALB /api source and the ALB -> nginx segment."
  value       = aws_lb_target_group.path_route["frontend-api"].arn_suffix
}

# ---- AIOps agent (v1.5.0, aiops-agent.tf) ------------------------------------------------------

output "aiops_agent_webhook" {
  description = "The agent's in-cluster webhook (Alertmanager receiver aiops-agent). Not reachable from outside the cluster."
  value       = var.enable_aiops_agent ? "http://aiops-agent.monitoring.svc:8080/alertmanager" : null
}

output "aiops_agent_role_arn" {
  description = "IAM role of the agent's pods (Pod Identity): Bedrock inference on the listed models, CloudWatch/ELB read."
  value       = try(aws_iam_role.aiops_agent[0].arn, null)
}

output "aiops_rbac_check" {
  description = "Proves the agent is read-only in Kubernetes and IAM (run from the workstation or the laptop)."
  value       = "scripts/check-aiops-rbac.sh"
}
