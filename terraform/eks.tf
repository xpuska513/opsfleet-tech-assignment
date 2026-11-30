module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.30.2"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  # Public endpoint so the POC is reachable with kubectl from a laptop. Every
  # request is still IAM-authenticated; production would go private + VPN.
  endpoint_public_access       = true
  endpoint_public_access_cidrs = var.endpoint_public_access_cidrs

  # Whoever runs `terraform apply` becomes cluster-admin. Terraform needs that to
  # install Karpenter; other users are added later as access entries.
  enable_cluster_creator_admin_permissions = true

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  addons = {
    coredns    = {}
    kube-proxy = {}
    # Networking must be up before nodes join.
    vpc-cni = {
      before_compute = true
    }
    # Karpenter's controller gets its AWS credentials through Pod Identity.
    eks-pod-identity-agent = {
      before_compute = true
    }
  }

  # Small fixed node group for Karpenter itself and cluster add-ons. Karpenter
  # can't run on nodes it manages, so this is the one group it doesn't own.
  # On-demand (never reclaimed) and Graviton (cheaper than x86).
  eks_managed_node_groups = {
    system = {
      ami_type       = "BOTTLEROCKET_ARM_64"
      instance_types = ["t4g.medium"]

      min_size     = 2
      max_size     = 3
      desired_size = 2

      # Keeps application pods off these nodes so they land on Karpenter nodes.
      # Karpenter and CoreDNS tolerate it; DaemonSets tolerate everything.
      taints = {
        critical_addons_only = {
          key    = "CriticalAddonsOnly"
          value  = "true"
          effect = "NO_SCHEDULE"
        }
      }
    }
  }

  # Karpenter attaches this security group to the nodes it launches.
  node_security_group_tags = {
    "karpenter.sh/discovery" = var.cluster_name
  }
}
