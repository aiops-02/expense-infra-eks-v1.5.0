# Must be running before Part 2 creates any TargetGroupBinding: it installs the
# targetgroupbindings.elbv2.k8s.aws CRD and keeps pod IPs registered in the
# target groups by watching each Service's EndpointSlices.
resource "helm_release" "lb_controller" {
  name       = "aws-load-balancer-controller"
  namespace  = "kube-system"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = var.lb_controller_chart_version

  values = [yamlencode({
    clusterName  = module.eks.cluster_name
    region       = var.aws_region
    vpcId        = module.vpc.vpc_id
    replicaCount = 1 # lab
    serviceAccount = {
      create = true
      name   = "aws-load-balancer-controller" # matches the Pod Identity association
    }
    # Otherwise the controller takes over every `type: LoadBalancer` Service.
    enableServiceMutatorWebhook = false
  })]

  wait    = true
  timeout = 600

  depends_on = [
    module.eks, # node group + pod identity agent
    aws_eks_pod_identity_association.lb_controller,
    aws_iam_role_policy_attachment.lb_controller,
  ]
}

# For `kubectl top` and HPA.
resource "helm_release" "metrics_server" {
  name       = "metrics-server"
  namespace  = "kube-system"
  repository = "https://kubernetes-sigs.github.io/metrics-server/"
  chart      = "metrics-server"
  version    = var.metrics_server_chart_version

  wait    = true
  timeout = 600

  depends_on = [module.eks]
}
