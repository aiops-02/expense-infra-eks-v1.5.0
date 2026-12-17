resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name = "gp3"
    annotations = {
      "storageclass.kubernetes.io/is-default-class" = "true"
    }
  }

  storage_provisioner    = "ebs.csi.aws.com"
  reclaim_policy         = "Delete"
  volume_binding_mode    = "WaitForFirstConsumer" # the volume is created in the pod's AZ
  allow_volume_expansion = true

  parameters = {
    type                        = "gp3"
    "csi.storage.k8s.io/fstype" = "ext4" # current name of the deprecated `fsType` parameter
  }

  depends_on = [module.eks]
}

# EKS still creates the legacy in-tree gp2 class. Clusters from 1.30 on no longer
# mark it default, but set the annotation explicitly so gp3 is the only default.
resource "kubernetes_annotations" "gp2_not_default" {
  api_version = "storage.k8s.io/v1"
  kind        = "StorageClass"

  metadata {
    name = "gp2"
  }

  annotations = {
    "storageclass.kubernetes.io/is-default-class" = "false"
  }

  force = true

  depends_on = [module.eks]
}
