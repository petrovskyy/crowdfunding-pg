# EKS module — wraps terraform-aws-modules/eks/aws.
# Managed node group, on-demand instances. OIDC enabled (mandatory for IRSA).
# Addons: vpc-cni, kube-proxy, coredns, aws-ebs-csi-driver, eks-pod-identity-agent.
#
# We do not install the AWS Load Balancer Controller via Terraform — the
# loadgen + collector + app traffic is all in-cluster (ClusterIP), and we
# don't expose the app outside the cluster. If you later need an ALB,
# install the LBC chart manually post-apply.

terraform {
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.70" }
    tls = { source = "hashicorp/tls", version = "~> 4.0" }
  }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.24"

  cluster_name    = var.name
  cluster_version = var.kubernetes_version

  vpc_id     = var.vpc_id
  subnet_ids = var.private_subnet_ids

  cluster_endpoint_public_access       = var.public_endpoint
  cluster_endpoint_public_access_cidrs = var.public_access_cidrs
  cluster_endpoint_private_access      = true

  enable_cluster_creator_admin_permissions = true

  # IRSA = OIDC + IAM trust. The module v20+ always creates the OIDC
  # provider; setting enable_irsa is no-op but harmless on older versions.

  cluster_addons = {
    coredns = {
      most_recent = true
    }
    kube-proxy = {
      most_recent = true
    }
    vpc-cni = {
      most_recent = true
    }
    aws-ebs-csi-driver = {
      most_recent              = true
      service_account_role_arn = aws_iam_role.ebs_csi.arn
    }
    eks-pod-identity-agent = {
      most_recent = true
    }
  }

  eks_managed_node_groups = {
    default = {
      name           = "${var.name}-ng"
      instance_types = var.node_instance_types
      capacity_type  = "ON_DEMAND" # Predictability > cost for the study.

      min_size     = 1
      max_size     = max(var.node_desired_size + 2, 5)
      desired_size = var.node_desired_size

      disk_size = var.node_disk_gb

      labels = {
        "pgskip.io/role" = "workload"
      }
    }
  }

  tags = var.tags
}

# IAM role for the EBS CSI driver (separate from the cluster role).
data "aws_iam_policy_document" "ebs_csi_assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [module.eks.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${module.eks.oidc_provider}:sub"
      values   = ["system:serviceaccount:kube-system:ebs-csi-controller-sa"]
    }
    condition {
      test     = "StringEquals"
      variable = "${module.eks.oidc_provider}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ebs_csi" {
  name               = "${var.name}-ebs-csi"
  assume_role_policy = data.aws_iam_policy_document.ebs_csi_assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

# Default StorageClass — gp3 instead of gp2. Created via a manifest applied by
# kubectl after apply (we don't pull in a kubernetes provider here to keep
# Terraform side-effects minimal). See aws/k8s/charts/storageclass-gp3.yaml.
