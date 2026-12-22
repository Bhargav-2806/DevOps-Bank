# ILLUSTRATIVE: not applied (no AWS access). Terraform is BSL-licensed now; banks use Terraform Enterprise/HCP, OpenTofu is the open fork.
# Module versions move fast: pin and read the module's upgrade notes before copying this.
terraform {
  required_providers { aws = { source = "hashicorp/aws", version = "~> 5.0" } }
}
provider "aws" { region = "ap-south-1" }

data "aws_availability_zones" "available" { state = "available" }
locals {
  name = "bank-prod"
  azs  = slice(data.aws_availability_zones.available.names, 0, 3)
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.0"
  name    = local.name
  cidr    = "10.20.0.0/16"
  azs     = local.azs
  private_subnets = ["10.20.0.0/19", "10.20.32.0/19", "10.20.64.0/19"]   # big: pods use these IPs
  public_subnets  = ["10.20.96.0/24", "10.20.97.0/24", "10.20.98.0/24"]  # only for internet-facing LBs / NAT
  enable_nat_gateway     = true
  one_nat_gateway_per_az = true
  # AWS Load Balancer Controller finds subnets by these tags
  public_subnet_tags  = { "kubernetes.io/role/elb" = 1 }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = 1, "karpenter.sh/discovery" = local.name }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.31"
  cluster_name    = local.name
  cluster_version = "1.33"
  vpc_id          = module.vpc.vpc_id
  subnet_ids      = module.vpc.private_subnets

  cluster_endpoint_public_access  = false
  cluster_endpoint_private_access = true
  authentication_mode             = "API"
  enable_irsa                     = true
  cluster_enabled_log_types       = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
  create_kms_key                  = true            # envelope encryption of Secrets
  cluster_encryption_config       = { resources = ["secrets"] }

  cluster_addons = {
    vpc-cni = {
      most_recent = false
      configuration_values = jsonencode({
        enableNetworkPolicy = "true"
        env = { ENABLE_PREFIX_DELEGATION = "true", WARM_PREFIX_TARGET = "1" }
      })
    }
    coredns                = {}
    kube-proxy             = {}
    eks-pod-identity-agent = {}
    aws-ebs-csi-driver     = { service_account_role_arn = module.ebs_csi_irsa.iam_role_arn }
  }

  eks_managed_node_groups = {
    system = {
      instance_types = ["m6i.large"]
      min_size     = 3
      max_size     = 3
      desired_size = 3
      taints = { addons = { key = "CriticalAddonsOnly", value = "true", effect = "NO_SCHEDULE" } }
    }
  }

  # Who may use kubectl: IAM roles mapped to Kubernetes access policies (replaces aws-auth ConfigMap)
  access_entries = {
    platform-admins = {
      principal_arn = "arn:aws:iam::111122223333:role/bank-platform-admin"
      policy_associations = { admin = {
        policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
        access_scope = { type = "cluster" }
      } }
    }
    app-developers = {
      principal_arn = "arn:aws:iam::111122223333:role/bank-dev-readonly"
      policy_associations = { view = {
        policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy"
        access_scope = { type = "namespace", namespaces = ["bank"] }
      } }
    }
  }
  tags = { env = "prod", owner = "platform-team" }
}

# IAM role for the EBS CSI driver (IRSA)
module "ebs_csi_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.0"
  role_name             = "${local.name}-ebs-csi"
  attach_ebs_csi_policy = true
  oidc_providers = { main = { provider_arn = module.eks.oidc_provider_arn, namespace_service_accounts = ["kube-system:ebs-csi-controller-sa"] } }
}

# IAM role for the accounts-api pod: read ONE secret (see ../../02-iam-irsa-pod-identity.md)
data "aws_iam_policy_document" "api_secret" {
  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = ["arn:aws:secretsmanager:ap-south-1:111122223333:secret:bank/prod/db-*"]
  }
}
resource "aws_iam_policy" "api_secret" {
  name   = "bank-accounts-api-secret"
  policy = data.aws_iam_policy_document.api_secret.json
}

module "api_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.0"
  role_name        = "${local.name}-accounts-api"
  role_policy_arns = { secret = aws_iam_policy.api_secret.arn }
  oidc_providers   = { main = { provider_arn = module.eks.oidc_provider_arn, namespace_service_accounts = ["bank:accounts-api"] } }
}
