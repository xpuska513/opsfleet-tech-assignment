locals {
  karpenter_version = "1.15.3" # 1.15.x is the line that supports Kubernetes 1.37
}

# AWS side: controller IAM role (via Pod Identity), node IAM role + its EKS
# access entry, and the SQS queue + EventBridge rules that deliver spot
# interruption warnings, so nodes are drained before AWS reclaims them.
module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.30.2"

  cluster_name = module.eks.cluster_name

  create_pod_identity_association = true

  # Fixed name, because the EC2NodeClass references the role by name.
  node_iam_role_use_name_prefix = false
  node_iam_role_name            = "${var.cluster_name}-karpenter-node"

  # Shell access through SSM Session Manager instead of SSH keys.
  node_iam_role_additional_policies = {
    AmazonSSMManagedInstanceCore = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  }
}

# public.ecr.aws auth avoids anonymous-pull rate limits and failures from a stale
# local docker login. This endpoint only exists in us-east-1.
data "aws_ecrpublic_authorization_token" "token" {
  region = "us-east-1"
}

# CRDs come from their own chart. Helm never upgrades CRDs shipped inside a
# chart, so this is what lets a later Karpenter upgrade also upgrade them.
resource "helm_release" "karpenter_crd" {
  name                = "karpenter-crd"
  namespace           = "kube-system"
  repository          = "oci://public.ecr.aws/karpenter"
  repository_username = data.aws_ecrpublic_authorization_token.token.user_name
  repository_password = data.aws_ecrpublic_authorization_token.token.password
  chart               = "karpenter-crd"
  version             = local.karpenter_version

  # Wait for the whole cluster: admin access entry, add-ons and the system node
  # group that Karpenter's pods will run on.
  depends_on = [module.eks]
}

resource "helm_release" "karpenter" {
  name                = "karpenter"
  namespace           = "kube-system"
  repository          = "oci://public.ecr.aws/karpenter"
  repository_username = data.aws_ecrpublic_authorization_token.token.user_name
  repository_password = data.aws_ecrpublic_authorization_token.token.password
  chart               = "karpenter"
  version             = local.karpenter_version
  skip_crds           = true # installed by karpenter-crd above

  values = [yamlencode({
    settings = {
      clusterName       = module.eks.cluster_name
      interruptionQueue = module.karpenter.queue_name
    }
    # Resolve DNS through the VPC resolver, not CoreDNS. CoreDNS may itself be
    # waiting on a node only Karpenter can create.
    dnsPolicy = "Default"
    controller = {
      resources = {
        requests = { cpu = "250m", memory = "512Mi" }
        limits   = { memory = "512Mi" }
      }
    }
  })]

  depends_on = [helm_release.karpenter_crd]
}

# The NodePool (what to launch) and EC2NodeClass (how to launch it), from the
# plain YAML in manifests/. The local charts/raw chart just applies them as-is.
# The YAML goes in as values on purpose: the helm provider only notices value
# or chart-version changes, so an edit to these files is a normal plan diff.
resource "helm_release" "karpenter_nodepool" {
  name      = "karpenter-nodepool"
  namespace = "kube-system"
  chart     = "${path.module}/charts/raw"

  values = [yamlencode({
    manifests = [
      templatefile("${path.module}/manifests/ec2nodeclass.yaml", {
        cluster_name = module.eks.cluster_name
        node_role    = module.karpenter.node_iam_role_name
      }),
      file("${path.module}/manifests/nodepool.yaml"),
    ]
  })]

  # On destroy, Helm waits until these objects are really gone. The
  # EC2NodeClass finalizer holds until Karpenter has terminated every node it
  # launched. Without this, Karpenter would be uninstalled first and its EC2
  # instances orphaned, which then blocks deleting the VPC.
  wait    = true
  timeout = 900

  depends_on = [helm_release.karpenter]
}
