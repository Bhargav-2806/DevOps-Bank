# 01. The EKS cluster: what it is made of, eksctl vs Terraform

> **Status: theory + code. Nothing was run on AWS (no access). All command output below is illustrative.**
> **Tools.** Open source: eksctl, OpenTofu, Cluster API. Banks: Terraform Enterprise / HCP Terraform (or CloudFormation/CDK), run from a pipeline with approvals. Interview line: "eksctl is great for learning and POCs, but prod clusters are code in Git, reviewed, planned and applied by a pipeline."
> **Local vs EKS.** KIND = 1 control-plane + 2 workers in Docker (`01-local-setup/kind-bank-prod.yaml`). On EKS, AWS runs the control plane for you; you own VPC, node groups, add-ons and everything on top.

## The simple picture
- **Control plane** (API server, etcd, scheduler): managed by AWS, spread over 3 AZs, you never see the nodes. You pay about $0.10/hour per cluster.
- **Data plane** (worker nodes): *you* choose how: **managed node groups** (EC2 in an Auto Scaling Group, AWS handles AMI and rolling updates), **Karpenter** (dynamic nodes, see 07), **Fargate** (serverless pods, limited), or **EKS Auto Mode** (AWS runs nodes, LB and storage add-ons for you).
- **VPC**: pods get real VPC IPs (see 03). Private subnets for nodes, public subnets only for load balancers/NAT.
- **Add-ons**: VPC CNI, CoreDNS, kube-proxy, EBS CSI, Pod Identity Agent: installed and upgraded through the EKS add-on API.
- **Auth**: IAM decides *who can call the API* (access entries, see 09); Kubernetes RBAC decides *what they can do*.

KIND to EKS in one table:

| Piece | KIND (now) | EKS (prod) |
|---|---|---|
| Cluster create | `kind create cluster --config ...` | `eksctl create cluster -f` / Terraform |
| Control plane | Docker container | AWS-managed, multi-AZ, private endpoint |
| Workers | 2 Docker nodes | managed node group (system) + Karpenter (workloads) |
| Network | kindnet | VPC CNI (pods = VPC IPs) |
| Secrets in etcd | plain | KMS envelope encryption |
| Cluster logs | `kubectl logs` only | control-plane logs to CloudWatch (`audit` for the auditor) |

## Code
- [code/eksctl-bank-prod.yaml](code/eksctl-bank-prod.yaml): the whole cluster in one file.
- [code/terraform/main.tf](code/terraform/main.tf): same thing as Terraform (VPC, EKS, add-ons, IRSA roles, access entries).

```bash
# ILLUSTRATIVE: what you would run
eksctl create cluster -f code/eksctl-bank-prod.yaml      # 15-20 minutes
aws eks update-kubeconfig --name bank-prod --region ap-south-1
kubectl get nodes -o wide
# NAME                        STATUS   ROLES    AGE   VERSION               INTERNAL-IP
# ip-10-20-3-41.ap-south-1... Ready    <none>   4m    v1.33.x-eks-xxxx      10.20.3.41
```
Terraform flow: `terraform init` -> `terraform plan -out tf.plan` (reviewed in the PR) -> `terraform apply tf.plan` from the pipeline. State lives in S3 with locking and KMS encryption.

## Bank-grade choices in the code (say these out loud)
1. **Private API endpoint only.** No public kubectl endpoint: access via VPN / Direct Connect / bastion.
2. **Nodes in private subnets**, IMDSv2 required, EBS encrypted.
3. **KMS envelope encryption** for Kubernetes Secrets.
4. **Control-plane logging on**, especially `audit` and `authenticator`.
5. **3 AZs**, spread everything (topology spread already in the chart: `spread.enabled: true`).
6. **Region `ap-south-1` (Mumbai)** (data stays in India); DR in `ap-south-2` (Hyderabad).
7. **Access entries, not `aws-auth` ConfigMap.**

## How to explain in an interview
**30-second answer.** "On EKS, AWS runs the control plane across three AZs; I own the VPC, the nodes and the add-ons. I define the cluster in Terraform: private endpoint, nodes in private subnets, KMS-encrypted Secrets, audit logs to CloudWatch, access via access entries. A small managed node group runs system pods and Karpenter provisions workload nodes. eksctl is fine for a lab, but Terraform in a pipeline gives review, history and repeatability, which a bank's auditors expect."

**Commands to show.** `aws eks describe-cluster --name bank-prod --query 'cluster.{v:version,ep:endpoint,pub:resourcesVpcConfig.endpointPublicAccess}'`, `aws eks list-addons`, `kubectl get nodes -o wide`, `kubectl get pods -A`.

**Likely follow-ups**
- *Managed node group vs Fargate vs Karpenter?* MNG: simple, AWS-patched AMIs, ASG-based scaling. Fargate: no node ops but no DaemonSets, no EBS volumes, per-pod pricing, hard to debug. Karpenter: fast, right-sized, cost-efficient nodes. Common bank answer: small MNG for system pods + Karpenter for workloads.
- *Why a private endpoint?* Reduces attack surface; the API is reachable only from the corporate network. Trade-off: CI runners must sit in the VPC.
- *What does AWS manage, what do you?* AWS: API server, etcd, control-plane upgrades on request. You: nodes, add-ons, workloads, upgrades order, security groups, IAM.
- *Why Terraform over eksctl?* Drift detection, modules, plan review, remote state; eksctl creates CloudFormation stacks that are harder to combine with the rest of the infra.
- *Terraform licence?* BSL since 2023; banks use paid Terraform Enterprise/HCP, or OpenTofu (open fork). Say you know the trade-off.
