output "cluster_name" {
  value       = module.eks_cluster.cluster_name
  description = "EKS cluster name"
}

output "cluster_endpoint" {
  value       = module.eks_cluster.cluster_endpoint
  description = "EKS cluster API server endpoint"
}

output "aws_region" {
  value       = data.aws_region.current.name
  description = "AWS region the cluster was deployed into"
}

output "configure_kubectl" {
  value       = "aws eks update-kubeconfig --region ${data.aws_region.current.name} --name ${module.eks_cluster.cluster_name}"
  description = "Run this command to configure kubectl after apply"
}

output "vpc_id" {
  value       = module.vpc.vpc_id
  description = "VPC ID"
}

output "private_subnet_ids" {
  value       = module.vpc.private_subnets
  description = "Private subnet IDs where worker nodes run"
}

output "efs_filesystem_id" {
  value       = aws_efs_file_system.efs.id
  description = "EFS filesystem ID"
}
