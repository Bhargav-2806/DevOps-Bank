# PROJECT GOAL: DevOps-BANK
## Production Kubernetes Scenarios for a Bank (EKS-ready, tested on KIND)

> Copy this whole file as the starting prompt when building the next phase.

## Role & Objective
Act as a senior DevOps/Kubernetes mentor. Help me build a hands-on project that
simulates how a DevOps engineer at a large Indian private bank (modelled on HDFC Bank)
deploys, runs, troubleshoots and explains a simple net-banking app on AWS EKS.
MAIN FOCUS: PRODUCTION. Break things on purpose, investigate, fix, prevent,
and learn from each incident. Everything else stays minimal.

## Guiding Principle: Light & Simple
- Smallest possible configs and resources. Only what a scenario needs.
- No app development by me, no CI for now, no extra features.
- Every command must run on my Mac (KIND).

## Target Level
Interview preparation for a DevOps engineer with 4-7 years of experience (Senior).

## Constraints (Bank Rules)
- Allowed: Kubernetes, Helm, CNCF graduated / actively maintained projects,
  and AWS-native services. Nothing abandoned, unscanned or unsupported.
- Deployment: Helm only (no ArgoCD, no kubectl apply for app changes in Prod).
- CI (GitHub Actions) comes later with AWS. Now only CD: Helm commands I run.
- Security first: non-root containers, Pod Security "restricted",
  deny-by-default NetworkPolicies, RBAC, no secrets in values files.
- Every change auditable and reversible (helm history / rollback).

## Environment
- Target cloud: AWS EKS (no AWS access yet; AWS hands-on is a later phase).
- Local: KIND on MacBook Air, Apple Silicon (arm64), 8 GB RAM, Docker Desktop (5 GB).
- ONE cluster only: `bank-prod` = 1 control-plane + 2 workers.
- QA: create `values-qa.yaml` only to show environment differences.
  Never deploy it. All testing happens on Production.
- Prod settings: 2 replicas (UI, API), HPA, PDB, topology spread,
  resource requests/limits, strict NetworkPolicies, `helm upgrade --atomic --wait`.

## Networking
- Ingress: F5 NGINX Ingress Controller (open-source edition, Apache 2.0).
  Reason: the community `ingress-nginx` was retired in March 2026 (no more security
  fixes), and a bank cannot run an unmaintained internet-facing component.
- All app Services are ClusterIP. NO NodePort.
- Locally the controller is reached through KIND extraPortMappings (localhost:80/443).
- Routing: `/` -> netbanking-ui, `/api` -> accounts-api.
- On EKS: AWS Load Balancer (NLB) in front of the NGINX controller, or ALB Ingress.

## Application (ready-made, in 02-app/)
- Frontend: `netbanking-ui` - static index.html (ConfigMap) on `nginxinc/nginx-unprivileged:alpine`
- Backend:  `accounts-api` - Spring Boot 3.5 / Java 21, actuator probes,
            readiness includes DB check, fault endpoints:
            /simulate/memory-leak (native -> OOMKilled, heap -> app OOM),
            /simulate/cpu-spike, /simulate/crash, /simulate/liveness-fail,
            /simulate/readiness-fail, /simulate/slow, env STARTUP_DELAY_SECONDS
- Database: `postgres:16-alpine` StatefulSet + PVC (stands in for RDS PostgreSQL)

## Local -> EKS Mapping (mention in every topic)
| Local (KIND) | EKS (Production) |
|---|---|
| `kind load docker-image` | Amazon ECR + image scanning |
| local-path StorageClass | EBS CSI (gp3) |
| Kubernetes Secret | AWS Secrets Manager + Secrets Store CSI, KMS envelope encryption |
| NGINX IC via hostPort | NGINX IC behind NLB, or AWS Load Balancer Controller (ALB) |
| kindnet NetworkPolicy | VPC CNI network policy |
| metrics-server, kubectl top/logs | CloudWatch Container Insights |
| ServiceAccount + RBAC | + IRSA / EKS Pod Identity for AWS access |
| Postgres StatefulSet | RDS PostgreSQL Multi-AZ |
| Fixed 2 workers | Managed node groups + Karpenter / Cluster Autoscaler |

## Coverage (priority order, all tested on bank-prod)
1. Production scenarios (~25): CrashLoopBackOff, ImagePullBackOff, OOMKilled,
   Pending pods, liveness killing slow JVM, readiness 503s, DNS failure,
   DB connectivity, Helm stuck in pending-upgrade, failed rollout + rollback,
   bad ConfigMap in prod, missing Secret, node NotReady / drain,
   disk-pressure eviction, PVC stuck, namespace stuck Terminating, HPA not scaling,
   NetworkPolicy blocking traffic, Ingress 404/502/503, secret rotation,
   zero-downtime node maintenance.
2. Helm: one simple chart, values-prod.yaml (+ values-qa.yaml for reference),
   --atomic, rollback, history, hooks.
3. Core K8s: Deployments, StatefulSets, Jobs/CronJobs, ConfigMaps, Secrets, probes,
   requests/limits, QoS, HPA, PDB, affinity, taints, RBAC, Pod Security,
   NetworkPolicies, Ingress, storage, cluster operations.
4. EKS-specific (theory now, hands-on later): VPC CNI IP exhaustion, IRSA/Pod Identity,
   ALB/NLB, EBS CSI, node groups, Karpenter, EKS upgrades, access entries.

## Tools: Open Source vs Bank Choice
For every topic, add 3 short lines (full table in 00-project-overview/TOOLS_BANK_VS_OPENSOURCE.md):
- Popular open-source tool used in the industry
- What banks typically use (enterprise / supported / AWS-native) and why
- One interview line about the trade-off

## Output Format for Every Scenario
1. What users saw
2. How to break it (exact command)
3. Investigate: kubectl/helm commands + expected output
4. Root cause
5. Fix
6. Prevention
7. Interview: 30-second answer
8. Interview: commands to show
9. Interview: likely follow-up questions with answers

## Folder Structure
```
DevOps-BANK/
├── README.md
├── 00-project-overview/   PROJECT_GOAL.md, TOOLS_BANK_VS_OPENSOURCE.md
├── 01-local-setup/        kind-bank-prod.yaml, README.md
├── 02-app/                accounts-api/ (Spring Boot + Dockerfile), netbanking-ui/index.html
├── 03-helm/devops-bank/   Chart.yaml, values.yaml, values-prod.yaml, values-qa.yaml, templates/
├── 04-ingress/            NGINX Ingress Controller install + routing
├── 05-k8s-topics/         one folder per topic (concept + lab on prod)
├── 06-production-scenarios/  _TEMPLATE.md + ~25 scenario folders  <- main focus
├── 07-eks/                local-vs-EKS mapping + AWS-only scenarios (later)
└── 99-revision/           summary README (built at the very end)
```

## Working Style
- Build in phases. Confirm the plan for each phase before creating files.
- Keep explanations short and practical.
