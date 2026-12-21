variable "project" {
  description = "Project tag on everything and the prefix for resource names."
  type        = string
  default     = "expense"
}

variable "environment" {
  description = "Environment tag."
  type        = string
  default     = "dev"
}

variable "repo_url" {
  description = "Clone URL of this repo, printed in the `drills` output (the workstation clones it for drills and scripts/check.sh)."
  type        = string
  default     = "https://github.com/aiops-02/expense-infra-eks-v1.5.0.git"
}

variable "aws_region" {
  description = "AWS region for the whole stack."
  type        = string
}

variable "cluster_name" {
  description = "EKS cluster name. Part 2 also uses it as the Prometheus `cluster` external label."
  type        = string
  default     = "expense-eks"
}

variable "cluster_version" {
  description = "Kubernetes version of the control plane and nodes (latest in EKS standard support at build time)."
  type        = string
  default     = "1.37"
}

variable "vpc_cidr" {
  description = "VPC CIDR."
  type        = string
  default     = "10.20.0.0/16"

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0)) && tonumber(split("/", var.vpc_cidr)[1]) <= 16
    error_message = "vpc_cidr must be a valid CIDR of /16 or larger (the subnets are /20 and /24 slices of it)."
  }
}

variable "node_instance_type" {
  description = "Instance type of the managed node group. t3.micro holds too few pods for this course."
  type        = string
  default     = "t3.medium"
}

variable "node_count" {
  description = "Desired node count (the node group scales between 2 and 3)."
  type        = number
  default     = 2

  validation {
    condition     = var.node_count >= 2 && var.node_count <= 3
    error_message = "node_count must be 2 or 3."
  }
}

variable "node_capacity_type" {
  description = "ON_DEMAND (default) or SPOT. Spot is cheaper but AWS can reclaim a node mid-class (seen twice in 30 minutes): its pods move to the other node, stateful pods can stay Pending (their EBS volumes are zonal) and counters reset. README \"Spot\"."
  type        = string
  default     = "ON_DEMAND"

  validation {
    condition     = contains(["SPOT", "ON_DEMAND"], var.node_capacity_type)
    error_message = "node_capacity_type must be SPOT or ON_DEMAND."
  }
}

variable "domain_name" {
  description = "Existing Route 53 PUBLIC hosted zone, e.g. example.com. The stack adds <hostname>.<domain> records and a *.<domain> certificate."
  type        = string
}

variable "hostnames" {
  description = "Sub-domain per route; FQDN = <value>.<domain_name>"
  type = object({
    app          = string
    grafana      = string
    prometheus   = string
    alertmanager = string
  })
  default = {
    app          = "expense"
    grafana      = "grafana"
    prometheus   = "prometheus"
    alertmanager = "alertmanager"
  }
}

variable "admin_principal_arn" {
  description = "IAM user/role ARN that gets AmazonEKSClusterAdminPolicy. Run Terraform as this principal: the kubernetes/helm providers authenticate with it."
  type        = string

  validation {
    condition     = can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:(user|role)/", var.admin_principal_arn))
    error_message = "admin_principal_arn must be an IAM user or role ARN (for SSO use the role ARN, not the assumed-role session ARN)."
  }
}

variable "additional_admin_principal_arns" {
  description = "Extra IAM user/role ARNs that get the same access entry as admin_principal_arn (AmazonEKSClusterAdminPolicy, cluster scope)."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for a in var.additional_admin_principal_arns : can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:(user|role)/", a))])
    error_message = "Each additional_admin_principal_arns entry must be an IAM user or role ARN (for SSO use the role ARN, not the assumed-role session ARN)."
  }

  validation {
    condition     = length(distinct(var.additional_admin_principal_arns)) == length(var.additional_admin_principal_arns) && !contains(var.additional_admin_principal_arns, var.admin_principal_arn)
    error_message = "additional_admin_principal_arns must not repeat an ARN or contain admin_principal_arn (EKS allows one access entry per principal)."
  }
}

variable "admin_cidrs" {
  description = "Who may open Grafana/Prometheus/Alertmanager, reach the public EKS API, and SSH to the workstation. Empty (default) = the public IP of the machine running Terraform, as <ip>/32 (locals.tf). Or set 1-4 entries yourself: an ALB rule allows 5 condition values and the host header uses one. The laptop running Terraform must be in it."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.admin_cidrs) <= 4
    error_message = "admin_cidrs takes at most 4 entries (ALB rule limit). For a larger class, use a VPN/NAT IP."
  }

  validation {
    condition     = alltrue([for c in var.admin_cidrs : can(cidrhost(c, 0)) && c != "0.0.0.0/0"])
    error_message = "Each admin_cidrs entry must be a valid CIDR such as 203.0.113.10/32, and not 0.0.0.0/0."
  }
}

variable "lb_controller_chart_version" {
  description = "aws-load-balancer-controller chart version. policies/aws-load-balancer-controller.json must be the IAM policy published for the same release."
  type        = string
  default     = "3.7.0"
}

variable "metrics_server_chart_version" {
  description = "metrics-server chart version."
  type        = string
  default     = "3.14.0"
}

# ---- Workstation (workstation.tf) --------------------------------------------

variable "enable_workstation" {
  description = "Create the expense-ws workstation (EC2 + SG + IAM role + access entry). false skips all of it."
  type        = bool
  default     = true
}

variable "workstation_ami_name" {
  description = "Name or name pattern of the JoinDevOps AMI. data.aws_ami.workstation picks the most recent match."
  type        = string
  default     = "Redhat-9-DevOps-Practice*"
}

variable "workstation_ami_owner" {
  description = "AWS account ID that owns the workstation AMI (JoinDevOps)."
  type        = string
  default     = "973714476881"

  validation {
    condition     = can(regex("^[0-9]{12}$", var.workstation_ami_owner))
    error_message = "workstation_ami_owner must be a 12-digit AWS account ID."
  }
}

variable "workstation_user" {
  description = "Default login user of the AMI. Gets the kubeconfig and the shell setup."
  type        = string
  default     = "ec2-user"
}

variable "workstation_instance_type" {
  description = "Workstation instance type. Only CLIs run there."
  type        = string
  default     = "t3.micro"
}

variable "workstation_volume_size" {
  description = "Root volume in GB (gp3). Must be at least the AMI snapshot size."
  type        = number
  default     = 20
}

variable "workstation_key_name" {
  description = "EC2 key pair for SSH. null if the AMI uses password login."
  type        = string
  default     = null
}

variable "helm_version" {
  description = "Helm release installed on the workstation (latest stable at build time)."
  type        = string
  default     = "v4.3.3"
}

variable "prometheus_version" {
  description = "Prometheus release whose promtool is installed on the workstation (same as the Prometheus in kps 94.5.0)."
  type        = string
  default     = "v3.16.0"
}

variable "alertmanager_version" {
  description = "Alertmanager release whose amtool is installed on the workstation (same as the Alertmanager in kps 94.5.0)."
  type        = string
  default     = "v0.35.1"
}

variable "yq_version" {
  description = "mikefarah/yq release installed on the workstation (latest stable at build time)."
  type        = string
  default     = "v4.54.3"
}

variable "loki_version" {
  description = "Loki release whose lokitool (LogQL rule lint/check) is installed on the workstation (same as the Loki in the loki chart)."
  type        = string
  default     = "v3.7.11"
}

variable "alloy_version" {
  description = "Alloy release installed on the workstation for `alloy fmt` / `alloy validate` of k8s/platform/alloy/config.alloy (same as the alloy chart's)."
  type        = string
  default     = "v1.22.1"
}

variable "k9s_version" {
  description = "k9s release installed on the workstation (latest stable at build time)."
  type        = string
  default     = "v0.60.0"
}

# ---- In-cluster deploy (k8s-platform.tf, k8s-expense.tf) ----------------------

variable "kps_chart_version" {
  description = "prometheus-community/kube-prometheus-stack chart version (monitoring/versions.md)."
  type        = string
  default     = "94.5.0"
}

variable "blackbox_chart_version" {
  description = "prometheus-community/prometheus-blackbox-exporter chart version (monitoring/versions.md)."
  type        = string
  default     = "12.1.0"
}

# ---- Logs (logging.tf) ----------------------------------------------------------

variable "loki_chart_version" {
  description = "Community chart loki (https://grafana-community.github.io/helm-charts) version (monitoring/versions.md)."
  type        = string
  default     = "22.0.0"
}

variable "alloy_chart_version" {
  description = "grafana/alloy chart version (monitoring/versions.md)."
  type        = string
  default     = "1.16.1"
}

variable "loki_retention_hours" {
  description = "How long Loki keeps logs (compactor retention). The S3 lifecycle rule deletes anything older than 30 days as a safety net."
  type        = number
  default     = 168

  validation {
    condition     = var.loki_retention_hours >= 24 && var.loki_retention_hours <= 720 && var.loki_retention_hours % 24 == 0
    error_message = "loki_retention_hours must be whole days between 24 and 720 (the index period is 24h; the bucket expires objects after 30 days)."
  }
}

variable "enable_alb_access_logs" {
  description = "Write the ALB's access logs to an S3 bucket: the ALB's own time per request (scripts/alb-request.sh). Not shipped to Loki. Files arrive about every 5 minutes."
  type        = bool
  default     = true
}

variable "alb_logs_retention_days" {
  description = "Days the ALB access log files stay in their S3 bucket (lifecycle rule)."
  type        = number
  default     = 7

  validation {
    condition     = var.alb_logs_retention_days >= 1 && var.alb_logs_retention_days <= 90
    error_message = "alb_logs_retention_days must be between 1 and 90."
  }
}

# ---- Traces (tracing.tf) ----------------------------------------------------------------

variable "tempo_chart_version" {
  description = "Community chart tempo (https://grafana-community.github.io/helm-charts, single binary) version (monitoring/versions.md)."
  type        = string
  default     = "3.2.2"
}

variable "tempo_retention_hours" {
  description = "How long Tempo keeps traces (block retention). The S3 lifecycle rule deletes anything older than 30 days as a safety net."
  type        = number
  default     = 72

  validation {
    condition     = var.tempo_retention_hours >= 1 && var.tempo_retention_hours <= 720
    error_message = "tempo_retention_hours must be between 1 and 720 (the bucket expires objects after 30 days)."
  }
}

# ---- Alerting: the only real secrets of the stack (terraform.tfvars, git-ignored)

variable "slack_webhook_expense" {
  description = "Slack incoming webhook of #expense-alerts (expense team). Secret alerting-secrets in namespace expense."
  type        = string
  sensitive   = true

  validation {
    condition     = can(regex("^https://hooks[.]slack[.]com/", var.slack_webhook_expense))
    error_message = "slack_webhook_expense must be a Slack incoming webhook URL (https://hooks.slack.com/...)."
  }
}

variable "slack_webhook_platform" {
  description = "Slack incoming webhook of #platform-alerts (platform team). Secret alertmanager-secrets in namespace monitoring. May be the same URL as slack_webhook_expense if only one channel exists."
  type        = string
  sensitive   = true

  validation {
    condition     = can(regex("^https://hooks[.]slack[.]com/", var.slack_webhook_platform))
    error_message = "slack_webhook_platform must be a Slack incoming webhook URL (https://hooks.slack.com/...)."
  }
}

variable "smtp_password" {
  description = "Gmail app password of alert_email_from (16 letters, no spaces). Goes into both alerting Secrets."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.smtp_password) > 0
    error_message = "smtp_password must not be empty."
  }
}

variable "alert_email_from" {
  description = "The Gmail account of the app password: sender of every alert e-mail and the SMTP login."
  type        = string

  validation {
    condition     = can(regex("^[^@ ]+@[^@ ]+[.][^@ ]+$", var.alert_email_from))
    error_message = "alert_email_from must be an e-mail address."
  }
}

variable "alert_email_expense" {
  description = "Recipient of critical expense alerts (expense team)."
  type        = string

  validation {
    condition     = can(regex("^[^@ ]+@[^@ ]+[.][^@ ]+$", var.alert_email_expense))
    error_message = "alert_email_expense must be an e-mail address."
  }
}

variable "alert_email_platform" {
  description = "Recipient of critical platform alerts and [INCIDENT] e-mails (platform team)."
  type        = string

  validation {
    condition     = can(regex("^[^@ ]+@[^@ ]+[.][^@ ]+$", var.alert_email_platform))
    error_message = "alert_email_platform must be an e-mail address."
  }
}

# ---- AIOps agent (v1.5.0, aiops-agent.tf, docs/aiops-agent.md) --------------------------------

variable "enable_aiops_agent" {
  description = "Deploy the AIOps incident agent and send every alert to it. false = v1.4.0 behaviour (no agent, no extra receiver)."
  type        = bool
  default     = true
}

variable "aiops_agent_image" {
  description = "The agent's container image (built from agent/, README \"AIOps agent: build the image\")."
  type        = string
  default     = "joindevops/expense-aiops-agent:1.1.0"
}

variable "bedrock_api" {
  description = "How the agent calls Claude on Bedrock. runtime (default): bedrock-runtime InvokeModel through a cross-region inference profile (model ID global.anthropic.… or us.anthropic.…). mantle: the bedrock-mantle Messages endpoint, in-region (model ID anthropic.…). In us-east-1, Claude Sonnet 5.5 has no in-region routing, so it needs runtime."
  type        = string
  default     = "runtime"

  validation {
    condition     = contains(["runtime", "mantle"], var.bedrock_api)
    error_message = "bedrock_api must be runtime or mantle."
  }
}

variable "bedrock_model_id" {
  description = "Claude model the agent uses. bedrock_api = runtime: an inference profile ID, e.g. global.anthropic.claude-sonnet-5-5 (Global) or us.anthropic.claude-sonnet-5-5 (Geo US). bedrock_api = mantle: e.g. anthropic.claude-sonnet-5-5. The IAM policy allows exactly this model (and the fallback)."
  type        = string
  default     = "global.anthropic.claude-sonnet-5-5"

  validation {
    condition = (var.bedrock_api == "mantle"
      ? startswith(var.bedrock_model_id, "anthropic.claude-")
    : can(regex("^(global|us|eu|apac|jp|au)\\.anthropic\\.claude-", var.bedrock_model_id)))
    error_message = "bedrock_model_id: with bedrock_api = runtime use an inference profile ID such as global.anthropic.claude-sonnet-5-5; with mantle use an ID such as anthropic.claude-sonnet-5-5."
  }
}

variable "bedrock_fallback_model_id" {
  description = "Model the agent retries on when the primary model refuses (client-side refusal fallback). Empty = no fallback. Same ID form as bedrock_model_id, e.g. global.anthropic.claude-sonnet-5 (runtime) or anthropic.claude-sonnet-5 (mantle)."
  type        = string
  default     = ""

  validation {
    condition     = var.bedrock_fallback_model_id == "" || can(regex("^((global|us|eu|apac|jp|au)\\.)?anthropic\\.claude-", var.bedrock_fallback_model_id))
    error_message = "bedrock_fallback_model_id must be empty or a Claude in Amazon Bedrock model ID."
  }
}

variable "bedrock_base_url" {
  description = "Override of the Bedrock endpoint URL. Empty (recommended) = the SDK default for bedrock_api: https://bedrock-runtime.<aws_region>.amazonaws.com or https://bedrock-mantle.<aws_region>.api.aws/anthropic."
  type        = string
  default     = ""
}

variable "aiops_effort" {
  description = "Claude effort level for investigations: low | medium | high (README \"Cost\")."
  type        = string
  default     = "medium"

  validation {
    condition     = contains(["low", "medium", "high"], var.aiops_effort)
    error_message = "aiops_effort must be low, medium or high."
  }
}

variable "slack_webhook_aiops" {
  description = "Slack incoming webhook the agent posts incidents to. May be the same URL as slack_webhook_platform / slack_webhook_expense (the existing alert channel)."
  type        = string
  sensitive   = true

  validation {
    condition     = can(regex("^https://hooks[.]slack[.]com/", var.slack_webhook_aiops))
    error_message = "slack_webhook_aiops must be a Slack incoming webhook URL (https://hooks.slack.com/...)."
  }
}

variable "slack_bot_token" {
  description = "Optional Slack bot token (xoxb-…, scopes chat:write and files:write) for one thread per incident: the root message is posted at once and edited as the state changes, everything else is a reply, and the incident Markdown is uploaded at CLOSED. Empty = the incoming webhook (no threads). Needs slack_channel_id and the bot invited to that channel (docs/aiops-agent.md §2.2)."
  type        = string
  default     = ""
  sensitive   = true

  validation {
    condition     = var.slack_bot_token == "" || startswith(var.slack_bot_token, "xoxb-")
    error_message = "slack_bot_token must be empty or a bot token starting with xoxb-."
  }
}

variable "slack_channel_id" {
  description = "Slack channel ID for the bot (e.g. C0123456789: channel name → View channel details → bottom). Required with slack_bot_token."
  type        = string
  default     = ""

  validation {
    condition     = (var.slack_channel_id == "" && var.slack_bot_token == "") || can(regex("^[CG][A-Z0-9]{8,}$", var.slack_channel_id))
    error_message = "slack_channel_id must be a channel ID like C0123456789 (set it whenever slack_bot_token is set)."
  }
}

variable "github_read_token" {
  description = "Optional fine-grained PAT, Contents: read on the repos in github_read_repos + incidents_repo. The repos are public: empty = anonymous reads (60 requests/hour, no code search)."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = var.github_read_token == "" || can(regex("^(github_pat_|ghs_)", var.github_read_token))
    error_message = "github_read_token must be empty or a fine-grained token (github_pat_...)."
  }
}

variable "github_incidents_token" {
  description = "Optional. Empty (default) = the agent does NOT commit: it writes the RCA files on its PVC and you copy them out with scripts/get-incidents.sh and commit by hand. Set a fine-grained PAT (Contents: read and write on the incidents repo ONLY) to let the agent commit itself."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = var.github_incidents_token == "" || can(regex("^(github_pat_|ghs_)", var.github_incidents_token))
    error_message = "github_incidents_token must be empty or a fine-grained token (github_pat_...)."
  }
}

variable "github_org" {
  description = "GitHub owner of the repos the agent reads and of the incidents repo."
  type        = string
  default     = "aiops-02"
}

variable "incidents_repo" {
  description = "Repo (in github_org) where the agent commits incident RCAs. Create it first with a README (README \"AIOps agent: setup\")."
  type        = string
  default     = "expense-incidents"
}

variable "github_read_repos" {
  description = "Repos (in github_org) the agent may read: infra, app code, migrations."
  type        = list(string)
  default     = ["expense-infra-eks-v1.5.0", "expense-backend-v1", "expense-frontend-v1", "expense-mysql-v1"]
}

variable "aiops_group_wait_seconds" {
  description = "How long the agent collects alerts into one incident before it investigates."
  type        = number
  default     = 120

  validation {
    condition     = var.aiops_group_wait_seconds >= 30 && var.aiops_group_wait_seconds <= 600
    error_message = "aiops_group_wait_seconds must be between 30 and 600."
  }
}

variable "aiops_watch_minutes" {
  description = "After the RCA, how long new alerts are handled as follow-ups of the incident (reset by each follow-up)."
  type        = number
  default     = 60

  validation {
    condition     = var.aiops_watch_minutes >= 10 && var.aiops_watch_minutes <= 240
    error_message = "aiops_watch_minutes must be between 10 and 240."
  }
}

variable "aiops_max_incident_hours" {
  description = "Hard cap on how long one incident stays open."
  type        = number
  default     = 6
}

variable "aiops_daily_token_budget" {
  description = "Bedrock tokens per UTC day (input + output + cache). Once spent, new incidents get an OPENED message only."
  type        = number
  default     = 5000000
}

variable "aiops_redact_emails" {
  description = "Replace e-mail addresses with [email] before anything goes to Bedrock, Slack or GitHub."
  type        = bool
  default     = true
}
