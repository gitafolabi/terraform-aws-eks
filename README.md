# Terraform AWS EKS — Production-Grade Kubernetes Cluster

Terraform configuration that provisions a fully production-ready Amazon EKS cluster on AWS, including VPC networking, IAM, storage (EBS + EFS), cluster autoscaling, and monitoring.

---

## Architecture

```
                      ┌──────────────────────────── AWS Account ─────────────────────────────────────┐
                      │                                                                                │
  Operator / CI/CD    │   ┌───────────────────────── VPC  10.0.0.0/16 ───────────────────────────┐   │
  (your VPN CIDR)     │   │                                                                       │   │
  ──────────────────► │   │  ┌──────────────────── Public Subnets ────────────────────────────┐  │   │
  HTTPS 443 only      │   │  │                                                                 │  │   │
  (EKS API server)    │   │  │  10.0.0.0/24  (AZ-a)   10.0.1.0/24  (AZ-b)  10.0.2.0/24 (AZ-c)  │  │   │
                      │   │  │  ┌────────────────┐    ┌────────────────┐   ┌────────────────┐  │  │   │
                      │   │  │  │  NAT Gateway   │    │  NAT Gateway   │   │  NAT Gateway   │  │  │   │
                      │   │  │  │  (HA, 1/AZ)    │    │  (HA, 1/AZ)    │   │  (HA, 1/AZ)    │  │  │   │
                      │   │  │  │  ALB / NLB     │    │  ALB / NLB     │   │  ALB / NLB     │  │  │   │
                      │   │  │  └───────┬────────┘    └───────┬────────┘   └───────┬────────┘  │  │   │
                      │   │  └──────────┼─────────────────────┼───────────────────┼────────────┘  │   │
                      │   │    outbound │ internet via NAT     │                   │               │   │
                      │   │  ┌──────────┼──────── Private Subnets ────────────────┼────────────┐  │   │
                      │   │  │          │                      │                   │            │  │   │
                      │   │  │  10.0.10.0/24 (AZ-a)  10.0.11.0/24 (AZ-b)  10.0.12.0/24 (AZ-c)  │  │   │
                      │   │  │  ┌────────────────┐   ┌────────────────┐   ┌────────────────┐  │  │   │
                      │   │  │  │ system-node x2 │   │ system-node x2 │   │                │  │  │   │
                      │   │  │  │ regular-node   │   │ regular-node   │   │ regular-node   │  │  │   │
                      │   │  │  │ spot-node      │   │ spot-node      │   │ spot-node      │  │  │   │
                      │   │  │  │ EFS mount tgt  │   │ EFS mount tgt  │   │ EFS mount tgt  │  │  │   │
                      │   │  │  └────────────────┘   └────────────────┘   └────────────────┘  │  │   │
                      │   │  └────────────────────────────────────────────────────────────────┘  │   │
                      │   └───────────────────────────────────────────────────────────────────────┘   │
                      │                                                                                │
                      │  ┌── EKS Control Plane (AWS-managed) ───┐  ┌── AWS Services ──────────────┐  │
                      │  │  API Server · etcd · Scheduler        │  │  EFS  (shared ReadWriteMany) │  │
                      │  │  Controller Manager · Authenticator   │  │  EBS  (per-pod gp3 volumes)  │  │
                      │  │  Logs ──────────────► CloudWatch      │  │  CloudWatch (audit logs 90d) │  │
                      │  └───────────────────────────────────────┘  │  S3         (Terraform state)│  │
                      │                                              │  DynamoDB   (state lock)     │  │
                      │  ┌── IAM / IRSA ─────────────────────────┐  └──────────────────────────────┘  │
                      │  │  EBS CSI role  ── ebs-csi-controller  │                                    │
                      │  │  EFS CSI role  ── efs-csi-controller  │                                    │
                      │  │  Autoscaler role─ cluster-autoscaler  │                                    │
                      │  │  Admin role    ── ops IAM group       │                                    │
                      │  └────────────────────────────────────────┘                                   │
                      └────────────────────────────────────────────────────────────────────────────────┘
```

---

## What Gets Deployed

| Resource | Details |
|---|---|
| **VPC** | `/16` CIDR, 3 public + 3 private subnets across 3 AZs |
| **NAT Gateways** | One per AZ by default (configurable to single for cost saving) |
| **EKS Cluster** | Managed control plane, Kubernetes 1.30, private + public endpoints |
| **Node group: system** | 2–5 × `t3.medium`, on-demand, `PREFER_NO_SCHEDULE` taint |
| **Node group: regular** | 1–10 × `t3.medium`, on-demand, general-purpose workloads |
| **Node group: spot** | 0–10 × mixed instance types, Spot pricing, 60–90% cost saving |
| **EBS CSI addon** | Managed addon with IRSA — provisions `gp3` volumes as PVCs |
| **EFS CSI addon** | Managed addon with IRSA — provisions shared `ReadWriteMany` volumes |
| **EFS Filesystem** | Encrypted, lifecycle tiering after 90 days, AWS Backup enabled |
| **Cluster Autoscaler** | Helm chart, IRSA-authenticated, runs on system nodes |
| **kube-prometheus-stack** | Prometheus + Grafana + Alertmanager in `monitoring` namespace |
| **CloudWatch Logs** | All 5 control-plane log streams, 90-day retention |
| **IAM Roles** | IRSA roles for EBS CSI, EFS CSI, Autoscaler; admin role + group |
| **S3 + DynamoDB** | Remote Terraform state with locking (pre-created, see Bootstrap) |

---

## Prerequisites

Install the following tools before you begin:

| Tool | Purpose | Install |
|---|---|---|
| [Terraform](https://developer.hashicorp.com/terraform/install) | Infrastructure provisioning | >= 1.5.0 |
| [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/install-cliv2.html) | AWS authentication and kubeconfig | >= 2.0 |
| [kubectl](https://kubernetes.io/docs/tasks/tools/) | Interact with the cluster | any recent |
| [Helm](https://helm.sh/docs/intro/install/) | (optional) inspect/override chart values | >= 3.0 |

You also need an **AWS account** with permissions to create: VPC, EKS, EC2, IAM, EFS, S3, DynamoDB, and CloudWatch resources.

---

## Bootstrap — One-Time Setup

These resources must exist **before** running `terraform init`, because Terraform uses them to store its own state.

### 1. Configure AWS credentials

```bash
aws configure --profile YOUR_PROFILE_NAME
export AWS_PROFILE=YOUR_PROFILE_NAME
```

Or use environment variables:

```bash
export AWS_ACCESS_KEY_ID=AKIA...
export AWS_SECRET_ACCESS_KEY=...
export AWS_DEFAULT_REGION=us-east-1
```

### 2. Create the S3 bucket for Terraform state

```bash
# Replace YOUR_BUCKET and YOUR_REGION
aws s3api create-bucket \
  --bucket YOUR_BUCKET \
  --region YOUR_REGION \
  --create-bucket-configuration LocationConstraint=YOUR_REGION

# Enable versioning so you can recover a previous state if needed
aws s3api put-bucket-versioning \
  --bucket YOUR_BUCKET \
  --versioning-configuration Status=Enabled

# Block all public access
aws s3api put-public-access-block \
  --bucket YOUR_BUCKET \
  --public-access-block-configuration "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true"
```

### 3. Create the DynamoDB table for state locking

```bash
aws dynamodb create-table \
  --table-name terraform-state-lock \
  --attribute-definitions AttributeName=LockID,AttributeType=S \
  --key-schema AttributeName=LockID,KeyType=HASH \
  --billing-mode PAY_PER_REQUEST \
  --region YOUR_REGION
```

> **Why?** Without the lock table, two engineers running `terraform apply` at the same time can corrupt the state file. DynamoDB provides atomic locking — the second apply waits or errors out rather than overwriting in-flight changes.

---

## Configuration

### Create a `terraform.tfvars` file

This file holds your environment-specific values and **must not be committed to Git** if it contains sensitive CIDRs.

```hcl
# terraform.tfvars

eks_cluster_name = "my-company-eks"

# REQUIRED: restrict API server access to your VPN or office IP.
# Find your IP: https://checkip.amazonaws.com
cluster_endpoint_public_access_cidrs = ["203.0.113.10/32"]

# Set to true to use a single NAT gateway (cheaper but not HA)
single_nat_gateway = false
```

### Key variables

| Variable | Default | Description |
|---|---|---|
| `eks_cluster_name` | `terraform-eks-demo` | Name prefix applied to every resource |
| `k8s_version` | `1.30` | Kubernetes version for the cluster |
| `cluster_endpoint_public_access_cidrs` | **required** | IPs allowed to reach the EKS API server |
| `single_nat_gateway` | `false` | `true` = one shared NAT (cheaper), `false` = one per AZ (HA) |
| `net_vpc_cidr_block` | `10.0.0.0/16` | VPC CIDR — 65,536 addresses |
| `net_private_subnet_cidr_blocks` | 3 × `/24` | Worker node subnets — one per AZ |
| `net_public_subnet_cidr_blocks` | 3 × `/24` | Load balancer subnets — one per AZ |
| `system_node_instance_type` | `t3.medium` | EC2 type for the system node pool |
| `system_node_asg_min_number` | `2` | Minimum system nodes (2 for HA across AZs) |
| `on_demand_node_instance_type` | `t3.medium` | EC2 type for the regular node pool |
| `spot_node_override_instance_types` | 4 × m5 variants | Instance types tried for Spot — diversity reduces interruptions |

Full variable reference: [variables.tf](variables.tf)

---

## Deploying

### Step 1 — Create a workspace

Workspaces give you separate Terraform state files for each environment, all managed from the same codebase.

```bash
# For a new environment
terraform workspace new dev

# Or switch to an existing one
terraform workspace select dev

# List all workspaces
terraform workspace list
```

### Step 2 — Initialise Terraform

```bash
terraform init \
  -backend-config="bucket=YOUR_BUCKET" \
  -backend-config="region=YOUR_REGION"
```

This downloads the required providers (AWS, Kubernetes, Helm) and modules (VPC, EKS, Security Group) into `.terraform/`.

### Step 3 — Review the plan

```bash
terraform plan
```

Terraform will print every resource it intends to create. Review it carefully before applying. A fresh deployment creates ~80–100 resources.

### Step 4 — Apply

```bash
terraform apply
```

Type `yes` when prompted. A full cluster deployment takes approximately **15–20 minutes**, most of which is the EKS control plane.

When complete, Terraform prints:

```
cluster_name      = "my-company-eks"
cluster_endpoint  = "https://XXXX.gr7.us-east-1.eks.amazonaws.com"
aws_region        = "us-east-1"
configure_kubectl = "aws eks update-kubeconfig --region us-east-1 --name my-company-eks"
```

### Step 5 — Configure kubectl

Copy and run the `configure_kubectl` output:

```bash
aws eks update-kubeconfig --region us-east-1 --name my-company-eks
```

Verify the cluster is reachable:

```bash
kubectl get nodes
```

You should see nodes in `Ready` state across multiple AZs.

### Step 6 — Run the post-deploy script

```bash
bash install.sh
```

This script:
1. Configures kubectl automatically using Terraform outputs
2. Runs a Kubernetes Job to fix EFS root directory permissions (required for pods to write to the shared volume)
3. Releases any stale EFS PersistentVolume claim reference

---

## Project Structure

```
terraform-aws-eks/
│
├── main.tf                          # All infrastructure resources
├── variables.tf                     # Input variable definitions and defaults
├── output.tf                        # Values printed after terraform apply
├── install.sh                       # Post-apply kubectl setup script
│
├── modules/
│   ├── eks_admin_iam_role/          # IAM role, group and policy for cluster admins
│   │   ├── main.tf
│   │   ├── variables.tf
│   │   └── output.tf
│   │
│   └── ebs_csi_driver_iam_role/     # IRSA role for the EBS CSI driver
│       ├── main.tf
│       ├── variables.tf
│       └── output.tf
│
├── efs-persistent-volume.t.yaml     # Template rendered into a Kubernetes PV manifest
└── fix-efs-file-permissions-job.yaml  # One-time Job to chmod the EFS root directory
```

---

## Node Pools

The cluster has three separate EC2 Auto Scaling Groups, each with a distinct purpose:

### System nodes (`system-node`)

```
min: 2   max: 5   type: t3.medium   on-demand
taint: node-role.kubernetes.io/system=system:PreferNoSchedule
label: node-role.kubernetes.io/system=system
```

Runs cluster-critical infrastructure: Cluster Autoscaler, Prometheus, Grafana, CoreDNS. The `PreferNoSchedule` taint means application pods will not land here unless they explicitly request it. Minimum of **2 nodes** ensures these services survive a single-node or single-AZ failure.

### Regular nodes (`regular-node`)

```
min: 1   max: 10   type: t3.medium   on-demand
label: node-role.kubernetes.io/regular=regular
```

General-purpose pool for application workloads. On-demand pricing guarantees availability. Use a `nodeSelector` in your pod spec to target this pool explicitly:

```yaml
nodeSelector:
  node-role.kubernetes.io/regular: regular
```

### Spot nodes (`spot-node`)

```
min: 0   max: 10   types: m5.large, m5a.large, m5d.large, m5ad.large   Spot pricing
taint: node-role.kubernetes.io/spot=spot:PreferNoSchedule
label: node-role.kubernetes.io/spot=spot, kubernetes.io/lifecycle=spot
```

Cost-optimised pool using AWS Spot instances (typically 60–90% cheaper than on-demand). Uses four instance types — if one type's spot capacity disappears, the autoscaler switches to another. **Only use this pool for fault-tolerant workloads** (batch jobs, stateless services) that can survive a sudden node interruption.

---

## Storage

### EBS — Block Storage (per-pod)

| Property | Value |
|---|---|
| StorageClass | `ebs-sc` (default) |
| Provisioner | `ebs.csi.aws.com` |
| Volume type | `gp3` |
| Access mode | `ReadWriteOnce` (one pod, one node) |
| Binding | `WaitForFirstConsumer` — created in the same AZ as the pod |

Use EBS for databases, stateful applications, and anything that needs fast, low-latency single-node storage.

```yaml
# Example PVC
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: my-db-data
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: ebs-sc
  resources:
    requests:
      storage: 20Gi
```

### EFS — Shared File Storage (multi-pod)

| Property | Value |
|---|---|
| StorageClass | `efs-sc` |
| Provisioner | `efs.csi.aws.com` |
| Access mode | `ReadWriteMany` (many pods, many nodes simultaneously) |
| Provisioning | Dynamic via EFS Access Points — each PVC gets an isolated directory |
| Backup | AWS Backup enabled |

Use EFS for shared configuration, ML model weights, build caches, or anything that multiple pods across multiple nodes need to read and write at the same time.

```yaml
# Example PVC
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: shared-assets
spec:
  accessModes: [ReadWriteMany]
  storageClassName: efs-sc
  resources:
    requests:
      storage: 5Gi
```

> **EFS vs EBS**: EBS is faster and cheaper for single-pod use. EFS costs more but can be mounted by hundreds of pods across every node in the cluster simultaneously.

---

## Monitoring

The [kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack) is deployed to the `monitoring` namespace. It includes:

- **Prometheus** — metrics collection and storage (30-day retention, 9 GB cap, backed by EBS)
- **Grafana** — dashboards and visualisation
- **Alertmanager** — alert routing and notification

### Access Grafana

```bash
# Port-forward Grafana to your local machine
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80

# Open in browser
open http://localhost:3000
```

Default credentials (change these in production via Helm values):

```
username: admin
password: prom-operator
```

### Access Prometheus

```bash
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090
open http://localhost:9090
```

---

## Cluster Autoscaler

The Cluster Autoscaler watches for pods in `Pending` state (not enough resources) and scales up the relevant ASG. It also scales down nodes that have been underutilised for 10+ minutes.

It runs on the **system node pool** and uses IRSA to authenticate to AWS — no static credentials are stored anywhere.

Key behaviours:
- Auto-discovers ASGs by the `kubernetes.io/cluster/<name>` tag
- Only scales ASGs tagged as `owned` by this cluster (scoped IAM policy)
- `protect_from_scale_in` ensures it drains pods gracefully before termination

---

## Adding EKS Admins

`terraform apply` creates an IAM **group** named `<cluster-name>-eks-admin`. Any IAM user added to this group can assume the admin role, which maps to `AmazonEKSClusterAdminPolicy` inside Kubernetes.

### Step 1 — Add the user to the IAM group

```bash
aws iam add-user-to-group \
  --group-name my-company-eks-eks-admin \
  --user-name alice
```

### Step 2 — The user assumes the role

**Option A — temporary credentials (manual)**

```bash
aws sts assume-role \
  --role-arn arn:aws:iam::YOUR_ACCOUNT_ID:role/my-company-eks-eks-admin \
  --role-session-name eks-session

# Export the returned credentials
export AWS_ACCESS_KEY_ID="..."
export AWS_SECRET_ACCESS_KEY="..."
export AWS_SESSION_TOKEN="..."
```

**Option B — named profile in `~/.aws/config` (recommended)**

```ini
[profile eks-admin]
role_arn       = arn:aws:iam::YOUR_ACCOUNT_ID:role/my-company-eks-eks-admin
source_profile = default
```

```bash
export AWS_PROFILE=eks-admin
aws eks update-kubeconfig --region us-east-1 --name my-company-eks
kubectl get nodes   # should work as cluster-admin
```

---

## CloudWatch Logs

All five EKS control-plane log streams are enabled with 90-day retention:

| Log stream | What it contains |
|---|---|
| `api` | Every request made to the Kubernetes API server |
| `audit` | Who did what — creates, deletes, updates on every resource |
| `authenticator` | IAM-to-Kubernetes identity mapping events |
| `controllerManager` | Deployment rollouts, ReplicaSet scaling decisions |
| `scheduler` | Pod-to-node assignment decisions |

Logs land in CloudWatch under `/aws/eks/<cluster-name>/cluster`. The **audit log** is the most important for security investigations and compliance.

---

## Multi-Environment Usage

Use Terraform workspaces to deploy the same configuration to multiple environments without duplicating code. Each workspace has its own isolated state file.

```bash
# Create environments
terraform workspace new dev
terraform workspace new staging
terraform workspace new prod

# Deploy to dev
terraform workspace select dev
terraform apply -var="eks_cluster_name=myapp-eks-dev"

# Deploy to prod (separate state, separate resources)
terraform workspace select prod
terraform apply -var="eks_cluster_name=myapp-eks-prod" \
                -var="single_nat_gateway=false"
```

The `terraform.workspace` variable is injected into every resource's `Environment` tag, so you can filter resources by environment in the AWS console.

---

## Tearing Down

```bash
terraform destroy
```

> **Important:** The EFS filesystem has `lifecycle { prevent_destroy = true }` set, which will block `terraform destroy` from succeeding while it contains data. This is intentional — it protects production data from accidental deletion.
>
> To destroy everything including the EFS:
> 1. Remove the `lifecycle { prevent_destroy = true }` block from the `aws_efs_file_system` resource in `main.tf`
> 2. Run `terraform apply` to update the state
> 3. Run `terraform destroy`

---

## How IRSA Works (Key Security Concept)

IRSA (IAM Roles for Service Accounts) is how pods get AWS permissions without any static credentials stored in the cluster.

```
Pod running in Kubernetes
  │
  │  1. Pod has a Kubernetes service account annotated with an IAM role ARN
  │
  ▼
Kubernetes injects a signed JWT token into the pod via a volume mount
  │
  │  2. Pod calls AWS API (e.g. "list EC2 instances")
  │
  ▼
AWS STS verifies:
  - Is this JWT signed by the cluster's OIDC provider?  ✓
  - Does the token's "sub" claim match the trusted service account?  ✓
  │
  ▼
AWS returns temporary credentials scoped to the annotated IAM role
```

Three IRSA roles are provisioned:

| Role | Trusted service account | AWS permissions |
|---|---|---|
| `<cluster>-ebs-csi-driver` | `kube-system/ebs-csi-controller-sa` | EC2 volume attach/create/delete |
| `<cluster>-efs-csi-driver` | `kube-system/efs-csi-controller-sa` | EFS access point management |
| `<cluster>-cluster-autoscaler` | `kube-system/cluster-autoscaler` | ASG describe/scale |

---

## Useful Commands

```bash
# Check all nodes and which pool they belong to
kubectl get nodes --show-labels

# Check running pods across all namespaces
kubectl get pods -A

# Check cluster autoscaler logs
kubectl -n kube-system logs -l app.kubernetes.io/name=aws-cluster-autoscaler --tail=50

# Check Prometheus targets
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090

# Describe an EFS PVC to see the provisioned Access Point
kubectl describe pvc <pvc-name>

# View EKS control-plane logs in CloudWatch
aws logs tail /aws/eks/<cluster-name>/cluster --follow
```

---

## References

- [terraform-aws-modules/eks](https://github.com/terraform-aws-modules/terraform-aws-eks)
- [terraform-aws-modules/vpc](https://github.com/terraform-aws-modules/terraform-aws-vpc)
- [AWS EKS Best Practices Guide](https://aws.github.io/aws-eks-best-practices/)
- [Kubernetes Cluster Autoscaler](https://github.com/kubernetes/autoscaler/tree/master/cluster-autoscaler)
- [kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack)
- [EBS CSI Driver](https://github.com/kubernetes-sigs/aws-ebs-csi-driver)
- [EFS CSI Driver](https://github.com/kubernetes-sigs/aws-efs-csi-driver)
