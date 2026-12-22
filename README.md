# DevOps-BANK

Production Kubernetes scenarios for a retail bank (modelled on HDFC Bank), EKS-ready and tested locally on KIND.

**Main focus: break Production on purpose, find the cause, fix it, prevent it, and explain it in an interview.**

| Folder | What's inside | Status |
|---|---|---|
| `00-project-overview/` | Project goal (copy-paste prompt) + open source vs bank tools table | Done |
| `01-local-setup/` | KIND config for the `bank-prod` cluster | Done |
| `02-app/` | Ready-made app: nginx UI, Spring Boot API with fault endpoints, PostgreSQL | Done |
| `03-helm/` | Helm chart, values-prod.yaml (+ values-qa.yaml for reference only) | Done, deployed on bank-prod |
| `04-ingress/` | F5 NGINX Ingress Controller, ClusterIP services only | Done, http://localhost works |
| `05-k8s-topics/` | Topic labs on prod | Later |
| `06-production-scenarios/` | 23 incidents: break, investigate, fix, interview answers (see its README). 22 (expired TLS cert) and 23 (HPA failure modes) are written but not yet run | 01-21 run on bank-prod |
| `07-eks/` | EKS theory + code (eksctl/Terraform, IRSA, VPC CNI, ECR, NLB, EBS, Karpenter, upgrades) and 8 AWS-only scenarios | Written, **not run** (no AWS access) |
| `08-prod-issues-extra/` | 12 real, sourced outages and advisories (no cluster run) | Written |
| `09-interview-questions/` | Questions asked in real interviews, mapped to the scenario that answers them | Growing |
| `99-revision/` | Revision summary | At the end |

## Quick start
```bash
# 1. Cluster
kind create cluster --config 01-local-setup/kind-bank-prod.yaml

# 2. Build the only custom image and load it into the cluster
docker build -t devops-bank/accounts-api:1.0.0 02-app/accounts-api
kind load docker-image devops-bank/accounts-api:1.0.0 --name bank-prod

# 3. Ingress controller + metrics-server, then the app (Helm only)
./04-ingress/install.sh
./03-helm/deploy-prod.sh
curl http://localhost/api/accounts      # or open http://localhost
```
# DevOps-Bank
