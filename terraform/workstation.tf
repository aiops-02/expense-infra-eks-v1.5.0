# expense-ws: an EC2 machine inside the cluster VPC with every CLI needed to
# work with the cluster (AWS CLI v2, kubectl, helm, k9s, kubeconfig).
# Everything here is on var.enable_workstation.
#
# Terraform stays on the laptop: the workstation is part of this state and must
# never run `terraform destroy` on itself.

locals {
  ws_count = var.enable_workstation ? 1 : 0
  ws_name  = "${var.project}-ws"
  ws_tags  = { Component = "workstation" }
}

data "aws_ami" "workstation" {
  count = local.ws_count

  most_recent = true
  owners      = [var.workstation_ami_owner]

  filter {
    name   = "name"
    values = [var.workstation_ami_name]
  }
}

# ---- Security groups ---------------------------------------------------------

resource "aws_security_group" "workstation" {
  count = local.ws_count

  name        = "${local.ws_name}-sg"
  description = "expense-ws workstation"
  vpc_id      = module.vpc.vpc_id

  tags = merge(local.ws_tags, { Name = "${local.ws_name}-sg" })
}

resource "aws_vpc_security_group_ingress_rule" "workstation_ssh" {
  for_each = var.enable_workstation ? toset(local.admin_cidrs) : toset([])

  security_group_id = aws_security_group.workstation[0].id
  description       = "SSH from admin_cidrs"
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_egress_rule" "workstation_all" {
  count = local.ws_count

  security_group_id = aws_security_group.workstation[0].id
  description       = "All egress (package repos, GitHub, AWS APIs, EKS endpoint)"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# The private API endpoint ENIs carry the module's cluster SG. Without this
# rule kubectl on the workstation fails with "i/o timeout".
resource "aws_vpc_security_group_ingress_rule" "cluster_api_from_workstation" {
  count = local.ws_count

  security_group_id            = module.eks.cluster_security_group_id
  description                  = "EKS private endpoint from expense-ws"
  referenced_security_group_id = aws_security_group.workstation[0].id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
}

# ---- IAM role + instance profile ---------------------------------------------

data "aws_iam_policy_document" "workstation_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "workstation" {
  count = local.ws_count

  name               = "${local.ws_name}-role"
  assume_role_policy = data.aws_iam_policy_document.workstation_trust.json

  tags = local.ws_tags
}

# Lab decision: no AWS permission debugging on the workstation. Anyone who can
# log in to it is an account admin: lab account only, destroy after class.
resource "aws_iam_role_policy_attachment" "workstation_admin" {
  count = local.ws_count

  role       = aws_iam_role.workstation[0].name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

resource "aws_iam_instance_profile" "workstation" {
  count = local.ws_count

  name = "${local.ws_name}-role"
  role = aws_iam_role.workstation[0].name

  tags = local.ws_tags
}

# AdministratorAccess alone gives NO Kubernetes access: in API auth mode,
# Kubernetes permissions come only from access entries.
resource "aws_eks_access_entry" "workstation" {
  count = local.ws_count

  cluster_name  = module.eks.cluster_name
  principal_arn = aws_iam_role.workstation[0].arn
  type          = "STANDARD"

  tags = local.ws_tags
}

resource "aws_eks_access_policy_association" "workstation" {
  count = local.ws_count

  cluster_name  = module.eks.cluster_name
  principal_arn = aws_eks_access_entry.workstation[0].principal_arn
  policy_arn    = local.cluster_admin_policy_arn

  access_scope {
    type = "cluster"
  }
}

# ---- Instance ----------------------------------------------------------------

resource "aws_instance" "workstation" {
  count = local.ws_count

  ami                         = data.aws_ami.workstation[0].id
  instance_type               = var.workstation_instance_type
  subnet_id                   = module.vpc.public_subnets[0]
  associate_public_ip_address = true
  vpc_security_group_ids      = [aws_security_group.workstation[0].id]
  iam_instance_profile        = aws_iam_instance_profile.workstation[0].name
  key_name                    = var.workstation_key_name

  root_block_device {
    volume_size = var.workstation_volume_size
    volume_type = "gp3"
  }

  metadata_options {
    http_tokens   = "required" # IMDSv2
    http_endpoint = "enabled"
  }

  user_data = templatefile("${path.module}/templates/workstation.sh.tftpl", {
    user                 = var.workstation_user
    role_name            = aws_iam_role.workstation[0].name
    region               = var.aws_region
    cluster_name         = module.eks.cluster_name
    cluster_version      = var.cluster_version
    helm_version         = var.helm_version
    k9s_version          = var.k9s_version
    prometheus_version   = var.prometheus_version
    alertmanager_version = var.alertmanager_version
    yq_version           = var.yq_version
    loki_version         = var.loki_version
    alloy_version        = var.alloy_version
    domain               = var.domain_name
    tg_frontend          = aws_lb_target_group.route["frontend"].arn
    tg_frontend_api      = aws_lb_target_group.path_route["frontend-api"].arn
    tg_grafana           = aws_lb_target_group.route["grafana"].arn
    tg_prometheus        = aws_lb_target_group.route["prometheus"].arn
    tg_alertmanager      = aws_lb_target_group.route["alertmanager"].arn
  })

  tags = merge(local.ws_tags, { Name = local.ws_name })

  # Userdata runs `aws eks update-kubeconfig` and ws-check, so the cluster, the
  # role's access entry and the 443 rule must exist first.
  depends_on = [
    module.eks,
    aws_eks_access_policy_association.workstation,
    aws_vpc_security_group_ingress_rule.cluster_api_from_workstation,
    helm_release.lb_controller,
  ]

  # A new AMI or userdata does not recreate the machine. Recreate on purpose:
  #   terraform apply -replace='aws_instance.workstation[0]'
  lifecycle {
    ignore_changes = [ami, user_data]
  }
}
