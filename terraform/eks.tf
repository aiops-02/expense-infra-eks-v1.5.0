module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name               = var.cluster_name
  kubernetes_version = var.cluster_version

  # Public API endpoint only from admin_cidrs (the laptop running Terraform must
  # be in it). The private endpoint serves the workstation inside the VPC, so it
  # keeps working when the home IP changes.
  endpoint_public_access       = true
  endpoint_public_access_cidrs = local.admin_cidrs
  endpoint_private_access      = true

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  # Lab cluster, destroyed after every class: skip extras that slow down or
  # outlive `terraform destroy`.
  enable_irsa                 = false # Pod Identity instead (iam.tf)
  create_kms_key              = false # secrets still encrypted with an AWS-owned key
  encryption_config           = null
  create_cloudwatch_log_group = false # EKS would recreate it and the next apply fails
  enabled_log_types           = []

  # Access entries only, no aws-auth ConfigMap. Access is exactly what the
  # variables say: admin_principal_arn, additional_admin_principal_arns, and the
  # workstation role (workstation.tf). The creator gets nothing implicit.
  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = false
  # Key "admin" is unchanged from Part 1, so the existing entry is kept as is.
  access_entries = {
    for key, arn in merge(
      { admin = var.admin_principal_arn },
      { for arn in var.additional_admin_principal_arns : arn => arn },
      ) : key => {
      principal_arn       = arn
      policy_associations = local.cluster_admin_policy
    }
  }

  addons = {
    # before_compute: nodes must join with prefix delegation already on.
    vpc-cni = {
      most_recent    = true
      before_compute = true
      configuration_values = jsonencode({
        env = {
          ENABLE_PREFIX_DELEGATION = "true"
          WARM_PREFIX_TARGET       = "1"
        }
        # v1.5.0: the VPC CNI network policy engine, so NetworkPolicy objects are enforced. Only the
        # AIOps agent has one (k8s/platform/aiops-agent/networkpolicy.yaml); every other pod stays allow-all.
        enableNetworkPolicy = "true"
      })
    }
    eks-pod-identity-agent = {
      most_recent    = true
      before_compute = true
    }
    kube-proxy = { most_recent = true }
    coredns    = { most_recent = true }
    aws-ebs-csi-driver = {
      most_recent = true
      pod_identity_association = [{
        role_arn        = aws_iam_role.ebs_csi.arn
        service_account = "ebs-csi-controller-sa"
      }]
    }
  }

  eks_managed_node_groups = {
    default = {
      name           = "${var.project}-nodes"
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = [var.node_instance_type]
      capacity_type  = var.node_capacity_type

      min_size     = 2
      max_size     = 3
      desired_size = var.node_count # the module ignores later changes; scale with the console/CLI

      subnet_ids = module.vpc.private_subnets

      # With prefix delegation a t3.medium can run 110 pods (max-pods-calculator.sh)
      # instead of 17 with one IP per pod. Show it in class:
      #   kubectl describe node | grep -i pods
      cloudinit_pre_nodeadm = [{
        content_type = "application/node.eks.aws"
        content      = <<-EOT
          ---
          apiVersion: node.eks.aws/v1alpha1
          kind: NodeConfig
          spec:
            kubelet:
              config:
                maxPods: 110
        EOT
      }]

      tags = { Tier = "compute" }
    }
  }

  tags = { Tier = "compute" }
}
