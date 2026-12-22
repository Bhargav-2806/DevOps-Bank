# 02. Giving pods AWS permissions: IRSA and EKS Pod Identity

> **Status: theory + code. Nothing run on AWS. Outputs illustrative.**
> **Tools.** Open source: Vault + Kubernetes auth, External Secrets Operator, SPIFFE/SPIRE. Banks: IAM roles via IRSA/Pod Identity + Secrets Manager + KMS (all audited in CloudTrail), HashiCorp Vault Enterprise or CyberArk where already standard. Interview line: "Never put AWS keys in a Secret; give the pod an IAM role bound to its ServiceAccount, scoped to the one resource it needs."
> **Local vs EKS.** KIND has no AWS identity at all: the DB password is a plain Kubernetes Secret (`bank-db`). On EKS the API reads it from **Secrets Manager** using an IAM role, and the node role stays powerless.

## The problem
A pod on EC2 can call the node's IMDS and borrow the **node's** IAM role. That role is shared by every pod on the node, so one hacked pod = everyone's permissions. Fix: each workload gets its **own** short-lived role.

## Option A: IRSA (IAM Roles for Service Accounts)
1. The cluster has an **OIDC issuer URL**. Register it in IAM as an *OIDC identity provider* (`eksctl ... withOIDC: true`).
2. Create an IAM role whose **trust policy** says: "trust this OIDC provider, but only for `sub = system:serviceaccount:bank:accounts-api` and `aud = sts.amazonaws.com`" ([irsa-trust-policy.json](code/irsa-trust-policy.json)).
3. Annotate the ServiceAccount with the role ARN ([serviceaccount-irsa.yaml](code/serviceaccount-irsa.yaml)).
4. A mutating webhook injects env vars (`AWS_ROLE_ARN`, `AWS_WEB_IDENTITY_TOKEN_FILE`) and a **projected token** into pods using that SA. The AWS SDK calls `sts:AssumeRoleWithWebIdentity` and gets temporary credentials automatically.

## Option B: EKS Pod Identity (newer, simpler)
1. Install the add-on `eks-pod-identity-agent` (a DaemonSet).
2. Role trust policy trusts the service `pods.eks.amazonaws.com` ([pod-identity-trust-policy.json](code/pod-identity-trust-policy.json)). It is the **same** for every role: no OIDC ARN, no per-cluster edit.
3. Create an association: cluster + namespace + ServiceAccount -> role. No annotation on the SA.
```bash
# ILLUSTRATIVE
aws eks create-addon --cluster-name bank-prod --addon-name eks-pod-identity-agent
aws eks create-pod-identity-association --cluster-name bank-prod \
  --namespace bank --service-account accounts-api \
  --role-arn arn:aws:iam::111122223333:role/bank-prod-accounts-api
aws eks list-pod-identity-associations --cluster-name bank-prod
```
Pods get `AWS_CONTAINER_CREDENTIALS_FULL_URI` pointing to the agent on the node.

## IRSA vs Pod Identity
| | IRSA | Pod Identity |
|---|---|---|
| Setup | OIDC provider per cluster, trust policy names the provider | One agent add-on, one reusable trust policy |
| Reuse one role across clusters | Edit trust policy for each cluster | Works as is |
| Role session tags (ABAC) | Limited | Yes (cluster, namespace, SA tags) |
| Works on Fargate / outside EKS (EKS Anywhere) | Yes / yes | No / no (needs the agent, EC2 nodes) |
| Needs SDK support | Old SDKs ok | SDK must be recent enough for container credentials |
Rule of thumb: **Pod Identity for new EC2-based clusters, IRSA for Fargate and older SDKs**. Many banks still run IRSA; both are fine.

## Applying it to the DevOps-BANK chart
- Today every pod uses the `default` SA with `automountServiceAccountToken: false`. For IRSA/Pod Identity, the chart needs one **dedicated SA per workload** (`accounts-api`, and later an `external-secrets`/CSI role). Small chart change, planned for the EKS phase, not applied to the KIND chart.
- Least privilege example (in [terraform/main.tf](code/terraform/main.tf)): `secretsmanager:GetSecretValue` on `bank/prod/db-*` only. Not `*`.
- How the DB password gets in: **Secrets Store CSI Driver + AWS provider** mounts the secret as a file/Secret, or **External Secrets Operator** syncs it. Both use the pod/controller role. Rotation = update Secrets Manager (see scenario 16) and roll the pods.

## Debug flow (see scenario 02)
`kubectl describe pod` (env + token volume present?) -> `kubectl get sa -o yaml` (annotation) -> `aws sts get-caller-identity` from inside the pod -> compare trust policy `sub` with `system:serviceaccount:<ns>:<sa>` -> CloudTrail `AssumeRoleWithWebIdentity` events.

## How to explain in an interview
**30-second answer.** "Pods must not use the node role or static keys. With IRSA, I trust the cluster's OIDC provider in an IAM role, limited to one namespace/ServiceAccount, and annotate the SA; the SDK exchanges the projected token for short-lived credentials. Pod Identity does the same with an agent and an association, without per-cluster OIDC trust. The role is least-privilege, for example read one Secrets Manager secret, and every call shows in CloudTrail."

**Commands to show.** `kubectl -n bank get sa accounts-api -o yaml`, `kubectl -n bank exec deploy/accounts-api -- env | grep AWS_`, `aws sts get-caller-identity` (in the pod), `aws iam get-role --role-name ... --query Role.AssumeRolePolicyDocument`, `aws eks list-pod-identity-associations`.

**Likely follow-ups**
- *Why not node role?* Shared blast radius. Also set IMDS hop limit 1 and IMDSv2 so pods cannot reach it ([karpenter-nodepool.yaml](code/karpenter-nodepool.yaml)).
- *What is in the trust policy?* Federated principal (OIDC provider ARN), action `AssumeRoleWithWebIdentity`, conditions on `sub` and `aud`. A missing `sub` condition lets any SA in the cluster assume the role.
- *Token lifetime?* Projected token about 24h by default, auto-rotated; credentials from STS about 1h, SDK refreshes.
- *Pod gets AccessDenied but SA looks right?* Pod started before the annotation was added (webhook acts at pod creation: restart the pods), wrong namespace/SA name in trust, or SDK too old.
- *How do you give the DB password?* Secrets Manager + CSI/External Secrets; never in values files.
