module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = local.name
  cidr = var.vpc_cidr
  azs  = local.azs

  # Private /20s: prefix delegation hands out /28 blocks per node, so leave room.
  private_subnets = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 4, i)]       # 10.20.0.0/20, 10.20.16.0/20
  public_subnets  = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 8, 240 + i)] # 10.20.240.0/24, 10.20.241.0/24

  enable_nat_gateway   = true
  single_nat_gateway   = true # one NAT for the lab; production uses one per AZ
  enable_dns_hostnames = true
  enable_dns_support   = true

  # Not needed for the Terraform-owned ALB, but lets a later Ingress lesson work.
  public_subnet_tags  = { "kubernetes.io/role/elb" = 1 }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = 1 }

  tags = { Tier = "network" }
}
