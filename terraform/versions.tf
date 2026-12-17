terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.0"
    }
    # Our plain YAML (k8s/): kubectl_manifest needs no cluster access and no CRDs at
    # plan time, unlike kubernetes_manifest.
    kubectl = {
      source  = "alekc/kubectl"
      version = "~> 2.4" # 2.4.1+ : lazy_load (providers.tf)
    }
    # data.http.my_ip (locals.tf): this machine's public IP when admin_cidrs is empty.
    http = {
      source  = "hashicorp/http"
      version = "~> 3.4"
    }
    # time_sleep.volume_cleanup (k8s-platform.tf): a pause on destroy only.
    time = {
      source  = "hashicorp/time"
      version = "~> 0.13"
    }
  }

  # Local state on purpose: one student, one stack, applied and destroyed every class.
}
