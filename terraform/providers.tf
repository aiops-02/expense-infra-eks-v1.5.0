provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}

# The three in-cluster providers fetch a short-lived token with the AWS CLI on every
# run (no static token in state). Run Terraform as var.admin_principal_arn: it is
# the only principal with an access entry.

provider "kubernetes" {
  host                   = module.eks.cluster_endpoint
  cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.aws_region]
  }
}

# helm provider v3: `kubernetes` and `exec` are attributes (= { ... }), not blocks.
# The provider embeds Helm: no helm CLI is needed on the laptop. Its repo list
# and cache live under .terraform/, so a local Helm install (stale repos,
# missing index files) cannot break plan/apply. Charts are fetched by URL.
provider "helm" {
  repository_config_path = "${path.module}/.terraform/helm/repositories.yaml"
  repository_cache       = "${path.module}/.terraform/helm/cache"

  kubernetes = {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)

    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.aws_region]
    }
  }
}

# Applies the plain YAML in k8s/ (kubectl_manifest). load_config_file = false:
# never read ~/.kube/config, same token as the two providers above.
# lazy_load = true: on the first plan the cluster does not exist yet, so host is
# "known after apply". Without it the provider fails right away ("no configuration
# has been provided"); with it the client is built on first use, during apply,
# when module.eks has its endpoint.
provider "kubectl" {
  host                   = module.eks.cluster_endpoint
  cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)
  load_config_file       = false
  lazy_load              = true

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.aws_region]
  }
}

# v1.5.0: Grafana's HTTP API through the ALB (https://grafana.<domain>, admin_cidrs only), with the
# committed lab admin login (k8s/platform/grafana-admin.yaml, read in aiops-agent.tf). Used only to
# create the AIOps agent's Viewer service account; nothing connects at plan time when it has no
# resources to refresh (first apply: Grafana does not exist yet).
provider "grafana" {
  url  = "https://${local.fqdns.grafana}"
  auth = "${local.grafana_admin["admin-user"]}:${local.grafana_admin["admin-password"]}"
}
