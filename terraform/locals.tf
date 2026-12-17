# The public IP of the machine running Terraform, asked on every plan/apply (only
# when admin_cidrs is left empty). Changed IP (new Wi-Fi, router restart) = the next
# plan updates the ALB rules, the EKS API allow-list and the workstation SSH rule.
data "http" "my_ip" {
  count = length(var.admin_cidrs) == 0 ? 1 : 0

  url = "https://checkip.amazonaws.com"

  lifecycle {
    postcondition {
      condition     = self.status_code == 200 && can(cidrhost("${chomp(self.response_body)}/32", 0))
      error_message = "Could not detect your public IPv4 address from checkip.amazonaws.com: set admin_cidrs in terraform.tfvars."
    }
  }
}

locals {
  name = "${var.project}-eks" # prefix for VPC, ALB and SG names

  # admin_cidrs from terraform.tfvars, or this machine's public IP as /32.
  admin_cidrs = length(var.admin_cidrs) > 0 ? var.admin_cidrs : ["${chomp(data.http.my_ip[0].response_body)}/32"]

  azs = slice(data.aws_availability_zones.available.names, 0, 2)

  # Single source of truth for the ALB. Target groups, listener rules, node SG
  # rules, DNS records and outputs all iterate over this map.
  # `port` is the CONTAINER port: target_type = "ip" registers podIP:containerPort.
  routes = {
    frontend     = { host = var.hostnames.app, port = 80, health = "/", restricted = false, priority = 10 }
    grafana      = { host = var.hostnames.grafana, port = 3000, health = "/api/health", restricted = true, priority = 20 }
    prometheus   = { host = var.hostnames.prometheus, port = 9090, health = "/-/healthy", restricted = true, priority = 30 }
    alertmanager = { host = var.hostnames.alertmanager, port = 9093, health = "/-/healthy", restricted = true, priority = 40 }
  }

  # Path rules inside a route's host: listener rules with the host AND a path, in their own target
  # group. The ALB evaluates the LOWEST priority number first, so each must be below its host rule's.
  # frontend-api: the same nginx pods (TargetGroupBinding frontend-api) in a second target group, so
  # CloudWatch's TargetResponseTime and RequestCount per target group give the ALB's time of the /api/
  # requests only. The frontend group also counts every static file (index.html, JS, CSS), and the
  # Request journey subtracted an average over a different set of requests.
  path_routes = {
    frontend-api = { route = "frontend", paths = ["/api/*"], priority = 5 }
  }

  fqdns = { for k, r in local.routes : k => "${r.host}.${var.domain_name}" }

  # Both SGs a pod ENI can carry (see alb.tf).
  node_sgs = {
    node    = module.eks.node_security_group_id
    primary = module.eks.cluster_primary_security_group_id
  }

  node_sg_rules = merge([
    for sg_key, _ in local.node_sgs : {
      for route_key, r in local.routes : "${sg_key}-${route_key}" => { sg = sg_key, route = route_key, port = r.port }
    }
  ]...)

  # AmazonEKSClusterAdminPolicy, cluster scope: every admin access entry
  # (eks.tf) and the workstation role (workstation.tf) get exactly this.
  cluster_admin_policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
  cluster_admin_policy = {
    cluster_admin = {
      policy_arn   = local.cluster_admin_policy_arn
      access_scope = { type = "cluster" }
    }
  }
}

data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

data "aws_route53_zone" "main" {
  name         = var.domain_name
  private_zone = false
}
