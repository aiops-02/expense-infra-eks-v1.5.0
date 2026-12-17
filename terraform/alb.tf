# ALB -> listener -> host rule -> target group -> pod IPs.
# Terraform owns the whole ALB. Part 2's TargetGroupBindings only tell the Load
# Balancer Controller which Service's pods belong in which target group.

# ---- Security groups ---------------------------------------------------------

resource "aws_security_group" "alb" {
  name        = "${local.name}-alb-sg"
  description = "Internet-facing ALB of the EKS stack"
  vpc_id      = module.vpc.vpc_id

  tags = { Name = "${local.name}-alb-sg", Tier = "edge" }
}

resource "aws_vpc_security_group_ingress_rule" "alb" {
  for_each = toset(["80", "443"])

  security_group_id = aws_security_group.alb.id
  description       = "HTTP/HTTPS from anywhere"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = tonumber(each.key)
  to_port           = tonumber(each.key)
}

resource "aws_vpc_security_group_egress_rule" "alb_to_vpc" {
  security_group_id = aws_security_group.alb.id
  description       = "To pod IPs in the VPC"
  cidr_ipv4         = var.vpc_cidr
  ip_protocol       = "-1"
}

# With the VPC CNI a pod uses the security groups of the node ENI it sits on.
# Depending on module settings that is the node SG or the cluster primary SG,
# so allow each container port from the ALB on BOTH. Without these rules the
# targets stay unhealthy with "Request timed out" (class drill 10).
resource "aws_vpc_security_group_ingress_rule" "nodes_from_alb" {
  for_each = local.node_sg_rules

  security_group_id            = local.node_sgs[each.value.sg]
  description                  = "ALB to ${each.value.route} pods"
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
}

# ---- Load balancer -----------------------------------------------------------

resource "aws_lb" "main" {
  name                       = "${local.name}-alb"
  internal                   = false
  load_balancer_type         = "application"
  security_groups            = [aws_security_group.alb.id]
  subnets                    = module.vpc.public_subnets
  idle_timeout               = 60
  drop_invalid_header_fields = true

  # enable_alb_access_logs (default true since v1.4.0): the ALB's own access logs, files in S3
  # (see the end of this file). The ALB's three times per request: scripts/alb-request.sh.
  dynamic "access_logs" {
    for_each = var.enable_alb_access_logs ? [1] : []

    content {
      bucket  = aws_s3_bucket.alb_logs[0].id
      prefix  = "alb"
      enabled = true
    }
  }

  tags = { Name = "${local.name}-alb", Tier = "edge" }

  # The ALB checks it may write into the bucket when logging is switched on.
  depends_on = [aws_s3_bucket_policy.alb_logs]
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.main.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"

    redirect {
      protocol    = "HTTPS"
      port        = "443"
      status_code = "HTTP_301"
    }
  }
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.main.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = aws_acm_certificate_validation.wildcard.certificate_arn

  # Unknown hosts, and restricted hosts from a non-admin IP, end here.
  default_action {
    type = "fixed-response"

    fixed_response {
      content_type = "text/plain"
      message_body = "unknown host"
      status_code  = "404"
    }
  }
}

# ---- Target groups: one per route, targets are pod IPs -----------------------

resource "aws_lb_target_group" "route" {
  for_each = local.routes

  name                 = "${var.project}-${each.key}" # <= 32 chars
  target_type          = "ip"
  protocol             = "HTTP"
  port                 = each.value.port
  vpc_id               = module.vpc.vpc_id
  deregistration_delay = 30 # faster demos than the 300 s default

  # Prometheus answers 302 on "/", so its check must be /-/healthy or the
  # target stays unhealthy and the ALB returns 502.
  health_check {
    path                = each.value.health
    matcher             = "200"
    interval            = 15
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }

  tags = { Name = "${var.project}-${each.key}", Tier = each.key == "frontend" ? "frontend" : "monitoring" }
}

resource "aws_lb_listener_rule" "route" {
  for_each = local.routes

  listener_arn = aws_lb_listener.https.arn
  priority     = each.value.priority

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.route[each.key].arn
  }

  condition {
    host_header {
      values = [local.fqdns[each.key]]
    }
  }

  # Monitoring UIs: admin IPs only. Everyone else falls through to the 404.
  dynamic "condition" {
    for_each = each.value.restricted ? [1] : []

    content {
      source_ip {
        values = local.admin_cidrs
      }
    }
  }
}

# ---- Path rules: a second target group for some paths of a host (local.path_routes) ----------
# Same port and health check as the route's own group; the pods are the same (a second
# TargetGroupBinding on the same Service). /api/health/ and /api/debug/ also go this way: the same
# nginx answers (debug: nginx's 404, scripts/check.sh --live).

resource "aws_lb_target_group" "path_route" {
  for_each = local.path_routes

  name                 = "${var.project}-${each.key}" # <= 32 chars
  target_type          = "ip"
  protocol             = "HTTP"
  port                 = local.routes[each.value.route].port
  vpc_id               = module.vpc.vpc_id
  deregistration_delay = 30

  health_check {
    path                = local.routes[each.value.route].health
    matcher             = "200"
    interval            = 15
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }

  tags = { Name = "${var.project}-${each.key}", Tier = "frontend" }
}

resource "aws_lb_listener_rule" "path_route" {
  for_each = local.path_routes

  listener_arn = aws_lb_listener.https.arn
  priority     = each.value.priority # below the host rule's: checked first

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.path_route[each.key].arn
  }

  condition {
    host_header {
      values = [local.fqdns[each.value.route]]
    }
  }

  condition {
    path_pattern {
      values = each.value.paths
    }
  }

  dynamic "condition" {
    for_each = local.routes[each.value.route].restricted ? [1] : []

    content {
      source_ip {
        values = local.admin_cidrs
      }
    }
  }
}

# ---- ALB access logs (enable_alb_access_logs, default true since v1.4.0) --------------------
# The ALB's own view of every request, NOT shipped to Loki: a managed service logs differently from
# a pod. The ALB writes gzip files into S3 about every 5 MINUTES, one space-separated line per request
# (fixed format, no JSON), under alb/AWSLogs/<account>/elasticloadbalancing/<region>/<yyyy>/<mm>/<dd>/.
# Each line has the ALB's three times: request_processing_time (ALB received the request -> sent it
# to the target), target_processing_time (sent -> first response byte back from the pod) and
# response_processing_time (-> sent to the client), plus the X-Amzn-Trace-Id it added ("Root=1-...").
# -1 in a time field = the ALB couldn't reach a target, or the target closed the connection.
# scripts/alb-request.sh prints one request's line; docs/athena-alb.sql queries them with SQL.
# Outputs alb_logs_bucket / alb_logs_prefix / alb_access_logs print where they are.

resource "aws_s3_bucket" "alb_logs" {
  count = var.enable_alb_access_logs ? 1 : 0

  bucket        = "${var.project}-alb-logs-${data.aws_caller_identity.current.account_id}-${var.aws_region}"
  force_destroy = true # lab: terraform destroy empties it first

  tags = { Name = "${var.project}-alb-logs", Tier = "edge" }
}

resource "aws_s3_bucket_public_access_block" "alb_logs" {
  count = var.enable_alb_access_logs ? 1 : 0

  bucket                  = aws_s3_bucket.alb_logs[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ALB access logs support SSE-S3 only (not KMS).
resource "aws_s3_bucket_server_side_encryption_configuration" "alb_logs" {
  count = var.enable_alb_access_logs ? 1 : 0

  bucket = aws_s3_bucket.alb_logs[0].id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "alb_logs" {
  count = var.enable_alb_access_logs ? 1 : 0

  bucket = aws_s3_bucket.alb_logs[0].id

  rule {
    id     = "expire-access-logs"
    status = "Enabled"

    filter {}

    expiration {
      days = var.alb_logs_retention_days # 7
    }
  }
}

# Who may write: Elastic Load Balancing's log delivery in this region. Older regions deliver as the
# region's ELB account (data.aws_elb_service_account), newer ones as the service principal; both
# are allowed, only into this account's prefix.
data "aws_elb_service_account" "main" {
  count = var.enable_alb_access_logs ? 1 : 0
}

data "aws_iam_policy_document" "alb_logs" {
  count = var.enable_alb_access_logs ? 1 : 0

  statement {
    sid       = "ElbLogDelivery"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.alb_logs[0].arn}/alb/AWSLogs/${data.aws_caller_identity.current.account_id}/*"]

    principals {
      type        = "AWS"
      identifiers = [data.aws_elb_service_account.main[0].arn]
    }
  }

  statement {
    sid       = "ElbLogDeliveryService"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.alb_logs[0].arn}/alb/AWSLogs/${data.aws_caller_identity.current.account_id}/*"]

    principals {
      type        = "Service"
      identifiers = ["logdelivery.elasticloadbalancing.amazonaws.com"]
    }
  }
}

resource "aws_s3_bucket_policy" "alb_logs" {
  count = var.enable_alb_access_logs ? 1 : 0

  bucket = aws_s3_bucket.alb_logs[0].id
  policy = data.aws_iam_policy_document.alb_logs[0].json

  depends_on = [aws_s3_bucket_public_access_block.alb_logs]
}
