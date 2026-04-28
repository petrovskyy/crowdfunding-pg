# VPC module — wraps terraform-aws-modules/vpc/aws.
# 2 AZs, 1 NAT (cost ~$32/mo vs $96 for 3-AZ HA NAT — fine for non-prod).
# Subnet tags ensure the AWS Load Balancer Controller and EKS auto-discover
# correctly. S3 + ECR VPC endpoints keep image pulls and run-result uploads
# off the NAT (NAT data transfer is the dominant idle cost otherwise).

terraform {
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.70" }
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, var.az_count)

  # Carve /20s out of the /16. Plenty of address space for EKS pod density.
  private_subnets = [for i in range(var.az_count) : cidrsubnet(var.cidr, 4, i)]
  public_subnets  = [for i in range(var.az_count) : cidrsubnet(var.cidr, 4, i + 8)]
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.13"

  name = var.name
  cidr = var.cidr

  azs             = local.azs
  private_subnets = local.private_subnets
  public_subnets  = local.public_subnets

  enable_nat_gateway = true
  single_nat_gateway = true # cost: 1 NAT in AZ-a vs N NATs.

  enable_dns_hostnames = true
  enable_dns_support   = true

  # EKS subnet discovery tags. The AWS LBC reads these.
  public_subnet_tags = {
    "kubernetes.io/role/elb" = 1
  }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb"                          = 1
    "kubernetes.io/cluster/${var.cluster_name}"                = "shared"
  }

  tags = var.tags
}

# ---- VPC endpoints --------------------------------------------------------
# Keep image pulls (ECR) and run-result uploads (S3) on the AWS backbone.
# Without these, every pod->ECR call hits the public internet via the NAT GW
# and you pay NAT data transfer.

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${data.aws_region.current.name}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.vpc.private_route_table_ids

  tags = merge(var.tags, { Name = "${var.name}-s3" })
}

resource "aws_vpc_endpoint" "ecr_api" {
  vpc_id              = module.vpc.vpc_id
  service_name        = "com.amazonaws.${data.aws_region.current.name}.ecr.api"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = module.vpc.private_subnets
  security_group_ids  = [aws_security_group.endpoints.id]
  private_dns_enabled = true

  tags = merge(var.tags, { Name = "${var.name}-ecr-api" })
}

resource "aws_vpc_endpoint" "ecr_dkr" {
  vpc_id              = module.vpc.vpc_id
  service_name        = "com.amazonaws.${data.aws_region.current.name}.ecr.dkr"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = module.vpc.private_subnets
  security_group_ids  = [aws_security_group.endpoints.id]
  private_dns_enabled = true

  tags = merge(var.tags, { Name = "${var.name}-ecr-dkr" })
}

resource "aws_security_group" "endpoints" {
  name        = "${var.name}-vpce"
  description = "Allow EKS nodes to reach interface VPC endpoints."
  vpc_id      = module.vpc.vpc_id

  ingress {
    description = "TLS from VPC."
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [var.cidr]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = var.tags
}

data "aws_region" "current" {}
