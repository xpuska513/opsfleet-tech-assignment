data "aws_availability_zones" "available" {
  # Regular AZs only, no Local/Wavelength zones.
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, 3)
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name = var.cluster_name
  cidr = var.vpc_cidr
  azs  = local.azs

  # Private /20 per AZ for nodes and pods (the VPC CNI gives every pod a VPC IP,
  # so these need to be big). Small public /24s only hold the NAT and load balancers.
  private_subnets = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 4, i)]
  public_subnets  = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 8, i + 48)]

  # One NAT keeps the POC cheap. For production use one per AZ
  # (single_nat_gateway = false) so losing an AZ doesn't cut egress for the others.
  enable_nat_gateway = true
  single_nat_gateway = true

  public_subnet_tags = {
    "kubernetes.io/role/elb" = 1
  }

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = 1
    # Karpenter launches nodes into subnets carrying this tag.
    "karpenter.sh/discovery" = var.cluster_name
  }
}
