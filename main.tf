terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.0"
    }
  }

  # Bootstrap: pre-create the S3 bucket and DynamoDB table before the first
  # terraform init, otherwise the backend cannot initialise.
  #
  #   aws s3api create-bucket --bucket <YOUR_BUCKET> --region <REGION>
  #   aws dynamodb create-table \
  #     --table-name terraform-state-lock \
  #     --attribute-definitions AttributeName=LockID,AttributeType=S \
  #     --key-schema AttributeName=LockID,KeyType=HASH \
  #     --billing-mode PAY_PER_REQUEST
  backend "s3" {
    dynamodb_table = "terraform-state-lock"
    encrypt        = true
    key            = "terraform-aws-eks.state"
  }
}

provider "aws" {}

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

# Use real AZ availability instead of assuming a/b/c/d exist in every region.
data "aws_availability_zones" "available" {
  state = "available"
}


# ─── VPC ──────────────────────────────────────────────────────────────────────

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "5.12.1"

  name                 = var.eks_cluster_name
  cidr                 = var.net_vpc_cidr_block
  enable_dns_hostnames = true

  # Slice to exactly as many AZs as we have private subnet CIDRs.
  azs             = slice(data.aws_availability_zones.available.names, 0, length(var.net_private_subnet_cidr_blocks))
  private_subnets = var.net_private_subnet_cidr_blocks
  public_subnets  = var.net_public_subnet_cidr_blocks

  # NAT gateway allows private-subnet workers to reach the internet
  # (for ECR pulls, SSM, etc.) without exposing node IPs publicly.
  enable_nat_gateway     = true
  single_nat_gateway     = var.single_nat_gateway
  one_nat_gateway_per_az = !var.single_nat_gateway

  public_subnet_tags = {
    "kubernetes.io/role/elb"                        = "1"
    "kubernetes.io/cluster/${var.eks_cluster_name}" = "shared"
  }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb"               = "1"
    "kubernetes.io/cluster/${var.eks_cluster_name}" = "shared"
  }

  tags = {
    Terraform   = "true"
    Environment = terraform.workspace
    Name        = var.eks_cluster_name
  }
}


# ─── EFS ──────────────────────────────────────────────────────────────────────

resource "aws_efs_file_system" "efs" {
  encrypted = true

  lifecycle_policy {
    transition_to_ia = "AFTER_90_DAYS"
  }

  # Prevent accidental destruction of shared storage in production.
  lifecycle {
    prevent_destroy = true
  }

  tags = {
    Terraform   = "true"
    Name        = var.eks_cluster_name
    Environment = terraform.workspace
  }
}

# Continuous AWS Backup for the EFS filesystem.
resource "aws_efs_backup_policy" "efs" {
  file_system_id = aws_efs_file_system.efs.id
  backup_policy {
    status = "ENABLED"
  }
}

module "efs_security_group" {
  source  = "terraform-aws-modules/security-group/aws"
  version = "5.1.0"

  name        = "${var.eks_cluster_name}-efs"
  description = "Security group for EFS storage"
  vpc_id      = module.vpc.vpc_id

  egress_rules = ["all-all"]
  ingress_with_source_security_group_id = [
    {
      from_port                = 2049
      to_port                  = 2049
      protocol                 = "tcp"
      description              = "Allow EKS worker nodes to connect to EFS"
      source_security_group_id = module.eks_cluster.node_security_group_id
    },
  ]

  tags = {
    Terraform   = "true"
    Name        = "${var.eks_cluster_name}-efs"
    Environment = terraform.workspace
  }
}

# Mount targets live in private subnets, co-located with the worker nodes.
resource "aws_efs_mount_target" "private_subnets" {
  count          = length(module.vpc.private_subnets)
  file_system_id = aws_efs_file_system.efs.id
  subnet_id      = module.vpc.private_subnets[count.index]
  security_groups = [module.efs_security_group.security_group_id]
}


# ─── EKS ADMIN IAM ────────────────────────────────────────────────────────────

module "eks_admin_iam_role" {
  source                    = "./modules/eks_admin_iam_role"
  eks_admin_iam_group_name  = "${var.eks_cluster_name}-eks-admin"
  eks_admin_iam_role_name   = "${var.eks_cluster_name}-eks-admin"
  eks_admin_iam_policy_name = "${var.eks_cluster_name}-eks-admin"
}


# ─── EBS CSI IRSA ─────────────────────────────────────────────────────────────
# Defined before the EKS module so the addon resource (below) can reference
# the role ARN. Terraform resolves the dependency chain automatically:
#   EKS cluster → OIDC provider → this role → aws_eks_addon

module "ebs_csi_driver_iam_role" {
  source = "./modules/ebs_csi_driver_iam_role"

  ebs_csi_driver_iam_role_name = "${var.eks_cluster_name}-ebs-csi-driver"
  oidc_provider_arn             = module.eks_cluster.oidc_provider_arn
  oidc_provider_url             = module.eks_cluster.cluster_oidc_issuer_url
}


# ─── EKS CLUSTER ──────────────────────────────────────────────────────────────

module "eks_cluster" {
  source          = "terraform-aws-modules/eks/aws"
  version         = "20.23.0"

  cluster_name    = var.eks_cluster_name
  cluster_version = var.k8s_version

  # Private endpoint: in-cluster and VPC traffic stays within AWS.
  # Public endpoint: kept so operators/CI can reach the API server,
  # but locked to the CIDRs in cluster_endpoint_public_access_cidrs.
  cluster_endpoint_private_access      = true
  cluster_endpoint_public_access       = true
  cluster_endpoint_public_access_cidrs = var.cluster_endpoint_public_access_cidrs

  # Workers in private subnets — not reachable directly from the internet.
  subnet_ids = module.vpc.private_subnets
  vpc_id     = module.vpc.vpc_id

  enable_irsa = true

  # Control-plane logs shipped to CloudWatch Logs for audit and debugging.
  cluster_enabled_log_types              = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
  cloudwatch_log_group_retention_in_days = 90

  cluster_addons = {
    coredns    = { most_recent = true }
    kube-proxy = { most_recent = true }
    vpc-cni    = { most_recent = true }
    # EBS/EFS CSI drivers are separate aws_eks_addon resources below to avoid
    # a circular dependency with their IRSA roles.
  }

  eks_managed_node_groups = {
    system = {
      name           = "system-node"
      instance_types = [var.system_node_instance_type]
      min_size       = var.system_node_asg_min_number
      max_size       = var.system_node_asg_max_number
      desired_size   = var.system_node_asg_desired_capacity

      block_device_mappings = {
        xvda = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size           = var.system_node_volume_size
            volume_type           = var.system_node_volume_type
            delete_on_termination = true
          }
        }
      }

      taints = {
        system = {
          key    = "node-role.kubernetes.io/system"
          value  = "system"
          effect = "PREFER_NO_SCHEDULE"
        }
      }

      labels = {
        "node-role.kubernetes.io/system" = "system"
      }
    }

    regular = {
      name           = "regular-node"
      instance_types = [var.on_demand_node_instance_type]
      min_size       = var.on_demand_node_asg_min_number
      max_size       = var.on_demand_node_asg_max_number
      desired_size   = var.on_demand_node_asg_desired_capacity

      block_device_mappings = {
        xvda = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size           = var.on_demand_node_volume_size
            volume_type           = var.on_demand_node_volume_type
            delete_on_termination = true
          }
        }
      }

      labels = {
        "node-role.kubernetes.io/regular" = "regular"
      }
    }

    spot = {
      name           = "spot-node"
      instance_types = var.spot_node_override_instance_types
      capacity_type  = "SPOT"
      min_size       = var.spot_node_asg_min_number
      max_size       = var.spot_node_asg_max_number
      desired_size   = var.spot_node_asg_desired_capacity

      block_device_mappings = {
        xvda = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size           = var.spot_node_volume_size
            volume_type           = var.spot_node_volume_type
            delete_on_termination = true
          }
        }
      }

      labels = {
        "node-role.kubernetes.io/spot" = "spot"
        "kubernetes.io/lifecycle"       = "spot"
      }

      taints = {
        spot = {
          key    = "node-role.kubernetes.io/spot"
          value  = "spot"
          effect = "PREFER_NO_SCHEDULE"
        }
      }
    }
  }

  # Replaces the old aws-auth ConfigMap / map_roles approach.
  access_entries = {
    admin = {
      principal_arn = module.eks_admin_iam_role.eks_admin_iam_role_arn
      policy_associations = {
        admin = {
          policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = { type = "cluster" }
        }
      }
    }
  }

  tags = {
    Terraform   = "true"
    Name        = var.eks_cluster_name
    Environment = terraform.workspace
    "kubernetes.io/cluster/${var.eks_cluster_name}" = "owned"
  }
}


# ─── KUBERNETES / HELM PROVIDERS ──────────────────────────────────────────────

data "aws_eks_cluster_auth" "eks" {
  name = module.eks_cluster.cluster_name
}

provider "kubernetes" {
  host                   = module.eks_cluster.cluster_endpoint
  cluster_ca_certificate = base64decode(module.eks_cluster.cluster_certificate_authority_data)
  token                  = data.aws_eks_cluster_auth.eks.token
}

provider "helm" {
  kubernetes {
    host                   = module.eks_cluster.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks_cluster.cluster_certificate_authority_data)
    token                  = data.aws_eks_cluster_auth.eks.token
  }
}


# ─── EBS CSI ADDON ────────────────────────────────────────────────────────────

resource "aws_eks_addon" "ebs_csi" {
  cluster_name             = module.eks_cluster.cluster_name
  addon_name               = "aws-ebs-csi-driver"
  service_account_role_arn = module.ebs_csi_driver_iam_role.ebs_csi_driver_iam_role_arn

  tags = {
    Terraform   = "true"
    Environment = terraform.workspace
  }
}


# ─── EFS CSI IRSA + ADDON ─────────────────────────────────────────────────────

data "aws_iam_policy_document" "efs_csi_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [module.eks_cluster.oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${replace(module.eks_cluster.cluster_oidc_issuer_url, "https://", "")}:sub"
      values   = ["system:serviceaccount:kube-system:efs-csi-controller-sa"]
    }
    condition {
      test     = "StringEquals"
      variable = "${replace(module.eks_cluster.cluster_oidc_issuer_url, "https://", "")}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "efs_csi_driver" {
  name               = "${var.eks_cluster_name}-efs-csi-driver"
  assume_role_policy = data.aws_iam_policy_document.efs_csi_assume.json
}

resource "aws_iam_role_policy_attachment" "efs_csi_driver" {
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEFSCSIDriverPolicy"
  role       = aws_iam_role.efs_csi_driver.name
}

resource "aws_eks_addon" "efs_csi" {
  cluster_name             = module.eks_cluster.cluster_name
  addon_name               = "aws-efs-csi-driver"
  service_account_role_arn = aws_iam_role.efs_csi_driver.arn

  tags = {
    Terraform   = "true"
    Environment = terraform.workspace
  }
}


# ─── STORAGE CLASSES ──────────────────────────────────────────────────────────

resource "kubernetes_storage_class" "ebs" {
  depends_on = [aws_eks_addon.ebs_csi]

  metadata {
    name = "ebs-sc"
    annotations = {
      "storageclass.kubernetes.io/is-default-class" = "true"
    }
  }
  storage_provisioner    = "ebs.csi.aws.com"
  reclaim_policy         = "Delete"
  allow_volume_expansion = true
  # WaitForFirstConsumer ensures EBS volumes are created in the same AZ as the pod.
  volume_binding_mode    = "WaitForFirstConsumer"
  parameters = {
    type = "gp3"
  }
}

resource "kubernetes_storage_class" "efs" {
  depends_on = [aws_eks_addon.efs_csi]

  metadata {
    name = "efs-sc"
  }
  storage_provisioner = "efs.csi.aws.com"
  # efs-ap mode creates an isolated Access Point per PVC — no shared root.
  parameters = {
    provisioningMode = "efs-ap"
    fileSystemId     = aws_efs_file_system.efs.id
    directoryPerms   = "700"
  }
}


# ─── EFS PERSISTENT VOLUME ────────────────────────────────────────────────────
# Static PV for workloads that need to bind to a specific named volume
# (e.g. the fix-efs-file-permissions job). New workloads should use
# the efs-sc StorageClass directly for dynamic provisioning.

resource "kubernetes_persistent_volume" "efs" {
  depends_on = [kubernetes_storage_class.efs]

  metadata {
    name = "efs-pv"
  }
  spec {
    capacity = {
      storage = "10Gi"
    }
    volume_mode                      = "Filesystem"
    access_modes                     = ["ReadWriteMany"]
    persistent_volume_reclaim_policy = "Retain"
    storage_class_name               = kubernetes_storage_class.efs.metadata[0].name

    persistent_volume_source {
      csi {
        driver        = "efs.csi.aws.com"
        volume_handle = aws_efs_file_system.efs.id
      }
    }
  }
}


# ─── CLUSTER AUTOSCALER IRSA ──────────────────────────────────────────────────

data "aws_iam_policy_document" "cluster_autoscaler" {
  statement {
    effect = "Allow"
    actions = [
      "autoscaling:DescribeAutoScalingGroups",
      "autoscaling:DescribeAutoScalingInstances",
      "autoscaling:DescribeLaunchConfigurations",
      "autoscaling:DescribeScalingActivities",
      "autoscaling:DescribeTags",
      "ec2:DescribeImages",
      "ec2:DescribeInstanceTypes",
      "ec2:DescribeLaunchTemplateVersions",
      "ec2:GetInstanceTypesFromInstanceRequirements",
      "eks:DescribeNodegroup",
    ]
    resources = ["*"]
  }
  statement {
    effect = "Allow"
    actions = [
      "autoscaling:SetDesiredCapacity",
      "autoscaling:TerminateInstanceInAutoScalingGroup",
    ]
    resources = ["*"]
    # Scope mutating actions to ASGs owned by this cluster only.
    condition {
      test     = "StringEquals"
      variable = "autoscaling:ResourceTag/kubernetes.io/cluster/${var.eks_cluster_name}"
      values   = ["owned"]
    }
  }
}

resource "aws_iam_policy" "cluster_autoscaler" {
  name   = "${var.eks_cluster_name}-cluster-autoscaler"
  policy = data.aws_iam_policy_document.cluster_autoscaler.json
}

data "aws_iam_policy_document" "cluster_autoscaler_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [module.eks_cluster.oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${replace(module.eks_cluster.cluster_oidc_issuer_url, "https://", "")}:sub"
      values   = ["system:serviceaccount:kube-system:cluster-autoscaler"]
    }
    condition {
      test     = "StringEquals"
      variable = "${replace(module.eks_cluster.cluster_oidc_issuer_url, "https://", "")}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cluster_autoscaler" {
  name               = "${var.eks_cluster_name}-cluster-autoscaler"
  assume_role_policy = data.aws_iam_policy_document.cluster_autoscaler_assume.json
}

resource "aws_iam_role_policy_attachment" "cluster_autoscaler" {
  policy_arn = aws_iam_policy.cluster_autoscaler.arn
  role       = aws_iam_role.cluster_autoscaler.name
}


# ─── MONITORING NAMESPACE ─────────────────────────────────────────────────────

resource "kubernetes_namespace" "monitoring" {
  depends_on = [module.eks_cluster]

  metadata {
    name = "monitoring"
  }
}


# ─── HELM: CLUSTER AUTOSCALER ─────────────────────────────────────────────────

resource "helm_release" "cluster_autoscaler" {
  depends_on = [module.eks_cluster]
  name       = "cluster-autoscaler"
  repository = "https://kubernetes.github.io/autoscaler"
  chart      = "cluster-autoscaler"
  namespace  = "kube-system"
  version    = "9.37.0"

  set {
    name  = "autoDiscovery.clusterName"
    value = module.eks_cluster.cluster_name
  }
  set {
    name  = "awsRegion"
    value = data.aws_region.current.name
  }
  set {
    name  = "nodeSelector.node-role\\.kubernetes\\.io/system"
    value = "system"
  }
  # IRSA: annotate the pod's service account to bind it to the IAM role.
  set {
    name  = "rbac.serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn"
    value = aws_iam_role.cluster_autoscaler.arn
  }
  set {
    name  = "rbac.create"
    value = "true"
  }
}

# Ensure at least one autoscaler pod survives voluntary node disruptions
# (e.g. node upgrades, AZ rebalancing).
resource "kubernetes_pod_disruption_budget_v1" "cluster_autoscaler" {
  depends_on = [helm_release.cluster_autoscaler]

  metadata {
    name      = "cluster-autoscaler"
    namespace = "kube-system"
  }
  spec {
    min_available = "1"
    selector {
      match_labels = {
        "app.kubernetes.io/name" = "aws-cluster-autoscaler"
      }
    }
  }
}


# ─── HELM: KUBE-PROMETHEUS-STACK ──────────────────────────────────────────────

resource "helm_release" "kube_prometheus_stack" {
  depends_on = [kubernetes_namespace.monitoring, kubernetes_storage_class.ebs]
  name       = "kube-prometheus-stack"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  namespace  = kubernetes_namespace.monitoring.metadata[0].name
  version    = "65.1.1"

  set {
    name  = "prometheus.prometheusSpec.retention"
    value = "30d"
  }
  set {
    name  = "prometheus.prometheusSpec.retentionSize"
    value = "9GB"
  }
  set {
    name  = "prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec.storageClassName"
    value = kubernetes_storage_class.ebs.metadata[0].name
  }
  set {
    name  = "prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec.accessModes[0]"
    value = "ReadWriteOnce"
  }
  set {
    name  = "prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec.resources.requests.storage"
    value = "10Gi"
  }
}
