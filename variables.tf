# Lock to your VPN CIDR or office IP range — never leave open in production.
# Find your current IP: https://checkip.amazonaws.com
variable "cluster_endpoint_public_access_cidrs" {
  type        = list(string)
  description = "CIDRs allowed to reach the EKS public API endpoint. Must be set explicitly — no open default."
}

# false = one NAT gateway per AZ (HA, higher cost)
# true  = single NAT gateway (lower cost, single point of failure)
variable "single_nat_gateway" {
  type        = bool
  default     = false
  description = "Use a single shared NAT gateway instead of one per AZ."
}

#########################################
########### vpc options #################
#########################################
variable "net_vpc_cidr_block" { default = "10.0.0.0/16" }

# Public subnets hold load balancers only — not worker nodes.
# Keep the count equal to net_private_subnet_cidr_blocks (one per AZ).
variable "net_public_subnet_cidr_blocks" {
  type    = list(string)
  default = ["10.0.0.0/24", "10.0.1.0/24", "10.0.2.0/24"]
}

variable "net_private_subnet_cidr_blocks" {
  type    = list(string)
  default = ["10.0.10.0/24", "10.0.11.0/24", "10.0.12.0/24"]
}

#########################################
####### eks cluster options #############
#########################################
variable "eks_cluster_name" { default = "terraform-eks-demo" }
variable "k8s_version"      { default = "1.30" }

#########################################
###### worker nodes options #############
#########################################

# System pool runs cluster-critical infra (autoscaler, monitoring).
# Min 2 across AZs avoids a single-node SPOF for these services.
variable "system_node_instance_type"        { default = "t3.medium" }
variable "system_node_volume_type"          { default = "gp3" }
variable "system_node_volume_size"          { default = 30 }
variable "system_node_asg_desired_capacity" { default = 2 }
variable "system_node_asg_min_number"       { default = 2 }
variable "system_node_asg_max_number"       { default = 5 }

variable "on_demand_node_instance_type"        { default = "t3.medium" }
variable "on_demand_node_volume_type"          { default = "gp3" }
variable "on_demand_node_volume_size"          { default = 30 }
variable "on_demand_node_asg_desired_capacity" { default = 1 }
variable "on_demand_node_asg_min_number"       { default = 1 }
variable "on_demand_node_asg_max_number"       { default = 10 }

# See EC2 Spot Advisor for current pricing
variable "spot_node_override_instance_types" {
  type    = list(string)
  default = ["m5.large", "m5a.large", "m5d.large", "m5ad.large"]
}
variable "spot_node_volume_type"          { default = "gp3" }
variable "spot_node_volume_size"          { default = 30 }
variable "spot_node_asg_desired_capacity" { default = 0 }
variable "spot_node_asg_min_number"       { default = 0 }
variable "spot_node_asg_max_number"       { default = 10 }
