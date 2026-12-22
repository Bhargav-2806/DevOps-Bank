# 07-eks: from KIND to Amazon EKS (theory + code + AWS-only scenarios)

> **Nothing here was run.** There is no AWS access yet, so every config is reviewed-by-reading and every command output is marked *illustrative*. When AWS access arrives, run each file and replace the illustrative output with real output. KIND `bank-prod` is untouched.
>
> Version numbers (EKS 1.33/1.34, module versions, add-on versions) are examples: check the current supported versions before using anything.

## How to read this folder
Order: theory 01 to 10, then the scenarios. Each doc has the same ending: **30-second answer, commands to show, likely follow-ups**, plus 3 tool lines (open source / bank choice / interview line) and a "Local vs EKS" note.

| # | Topic | KIND today | EKS in production |
|---|---|---|---|
| [01](01-cluster-eksctl-terraform.md) | Cluster as code | `kind-bank-prod.yaml` | eksctl / Terraform, private endpoint, 3 AZs |
| [02](02-iam-irsa-pod-identity.md) | AWS permissions for pods | K8s Secret, no AWS identity | IRSA or Pod Identity + Secrets Manager |
| [03](03-vpc-cni-networking.md) | Pod networking | kindnet | VPC CNI (real VPC IPs), prefix delegation, network policy |
| [04](04-ecr-images.md) | Images | `kind load docker-image` | ECR, immutable tags, scan, node-role pull |
| [05](05-nlb-alb-ingress.md) | Entry traffic | NGINX IC hostPort 80/443 | NLB (AWS LB Controller) in front of F5 NGINX IC, or ALB |
| [06](06-storage-ebs-csi.md) | Storage | local-path | EBS CSI gp3, `WaitForFirstConsumer`; DB on RDS Multi-AZ |
| [07](07-karpenter-autoscaling.md) | Node scaling | fixed 2 workers | Karpenter NodePool + EC2NodeClass |
| [08](08-eks-upgrades.md) | Upgrades | recreate cluster | one minor at a time, control plane, add-ons, nodes |
| [09](09-access-entries-and-security.md) | Who can kubectl | admin kubeconfig | SSO role to access entry to RBAC |
| [10](10-database-for-bank-apps.md) | Where the database lives + network diagrams | Postgres StatefulSet | RDS/Aurora Multi-AZ in isolated subnets, SGs, Secrets Manager, RDS Proxy; operator option; on-prem via Direct Connect |

Code (all illustrative): [code/](code): `eksctl-bank-prod.yaml`, `terraform/main.tf`, IRSA/Pod Identity trust policies, `serviceaccount-irsa.yaml`, `values-eks-nginx-ic.yaml`, `values-eks-prod.yaml` (Helm overlay for the existing chart), `storageclass-gp3.yaml`, `karpenter-nodepool.yaml`, `alb-ingress-alternative.yaml`, `ecr-lifecycle-policy.json`.

## EKS-only production scenarios (9-part format, same as 06)
| # | Scenario | Signal | Pairs with KIND scenario |
|---|---|---|---|
| [01](scenarios/01-vpc-cni-ip-exhaustion) | VPC CNI IP exhaustion | `ContainerCreating`, `failed to assign an IP address` | 06 Pending |
| [02](scenarios/02-irsa-accessdenied) | IRSA / Pod Identity AccessDenied | `AssumeRoleWithWebIdentity` / `GetSecretValue` denied | 08 missing Secret, 16 rotation |
| [03](scenarios/03-nlb-alb-unhealthy-targets) | NLB/ALB unhealthy targets | `describe-target-health`: Timeout / 404 | 13 Ingress errors |
| [04](scenarios/04-karpenter-not-provisioning) | Karpenter not provisioning | Pending + Karpenter logs | 06 Pending, 14 HPA |
| [05](scenarios/05-ecr-pull-auth) | ECR pull failure | `ImagePullBackOff` 401 / timeout / exec format | 05 ImagePullBackOff |
| [06](scenarios/06-ebs-volume-az-mismatch) | EBS volume AZ mismatch | `volume node affinity conflict` | 19 PVC / storage |
| [07](scenarios/07-failed-cluster-upgrade) | Failed cluster upgrade | `PodEvictionFailure`, removed APIs | 18 zero-downtime drain |
| [08](scenarios/08-kubectl-unauthorized-access-entries) | kubectl Unauthorized / Forbidden | access entries | RBAC basics |

## Mapping to the existing chart (03-helm)
- Image repository to ECR URL, `api.dbHost` to the RDS endpoint, `ingress.host` to the real DNS name: **values only** (`code/values-eks-prod.yaml`).
- Chart changes needed later, kept out of the KIND chart on purpose: a ServiceAccount per workload (IRSA/Pod Identity) and a switch to turn off the Postgres StatefulSet.
- Everything else (PDB, HPA, topology spread, NetworkPolicy, restricted Pod Security, `--atomic`) is reused as is.

## Interview framing for the whole phase
"I haven't run EKS in production on this project, but I rehearsed it: I know what EKS manages, what I own, how pods get IPs and AWS roles, how traffic arrives through an NLB to our NGINX IC, how nodes scale with Karpenter, how upgrades are done, and the first five commands I'd run for each failure." Be honest it's theory; the depth of the debugging flow is what counts.
