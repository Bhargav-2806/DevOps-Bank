# 09. Who can use the cluster: access entries, RBAC, extras

> **Status: theory + code. Nothing run on AWS. Outputs illustrative.**
> **Tools.** Open source: Kubernetes RBAC, Kyverno/OPA Gatekeeper, `kubectl-who-can`, rbac-manager. Banks: IAM Identity Center (SSO, MFA) or Okta/Azure AD -> IAM roles -> EKS access entries; privileged access via CyberArk; GuardDuty for EKS. Interview line: "Authentication is AWS IAM, authorization is Kubernetes RBAC (or EKS access policies); never share the cluster-creator admin."
> **Local vs EKS.** KIND: your kubeconfig is admin, no identity. EKS: every `kubectl` call is an IAM identity mapped to Kubernetes permissions, logged in CloudTrail and the audit log.

## How `kubectl` authenticates
`aws eks get-token` (via the kubeconfig `exec` plugin) signs an STS request -> the API server validates it with IAM -> finds an **access entry** for that IAM role/user -> applies the permissions.

## Access entries (replace the `aws-auth` ConfigMap)
- Old way: edit the `aws-auth` ConfigMap in `kube-system` (one typo could lock everybody out).
- New way: **API** (cluster auth mode `API`, or `API_AND_CONFIG_MAP` while migrating): create an *access entry* per IAM principal and attach an **access policy** or map it to Kubernetes groups for your own RBAC.
- AWS-managed access policies: `AmazonEKSClusterAdminPolicy`, `AmazonEKSAdminPolicy`, `AmazonEKSEditPolicy`, `AmazonEKSViewPolicy`. Scope: whole cluster or **namespaces** (like `bank`).
```bash
# ILLUSTRATIVE
aws eks create-access-entry --cluster-name bank-prod --principal-arn arn:aws:iam::111122223333:role/bank-dev-readonly
aws eks associate-access-policy --cluster-name bank-prod \
  --principal-arn arn:aws:iam::111122223333:role/bank-dev-readonly \
  --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy \
  --access-scope type=namespace,namespaces=bank
aws eks list-access-entries --cluster-name bank-prod
```
Terraform version is in [code/terraform/main.tf](code/terraform/main.tf) (`access_entries`).

## Bank hygiene
- Humans: SSO role per team (platform-admin, dev-readonly, auditor); **no IAM users, no long-lived keys**; MFA; session time-boxed.
- Break-glass role with alerting, used only during incidents.
- Remove `bootstrapClusterCreatorAdminPermissions` after setup (the creator has hidden admin by default).
- Keep **Pod Security `restricted`** on `bank` (already in `deploy-prod.sh`), RBAC least privilege, deny-by-default network policies.
- Secrets: KMS envelope encryption + Secrets Manager; GuardDuty EKS audit/runtime monitoring; control-plane `audit` log to CloudWatch with retention per policy.
- Private endpoint; node SSH disabled, use SSM Session Manager.

## How to explain in an interview
**30-second answer.** "People authenticate with IAM through SSO roles; EKS access entries map each role to a Kubernetes permission set, for example view-only on the `bank` namespace for developers and admin for the platform team. It is API-driven and auditable, replacing the fragile `aws-auth` ConfigMap. Combine it with RBAC, Pod Security restricted, private endpoint and audit logs to CloudWatch."

**Commands to show.** `aws eks list-access-entries`, `aws eks describe-access-entry`, `kubectl auth can-i --list -n bank`, `kubectl auth whoami`, `aws sts get-caller-identity`.

**Likely follow-ups**
- *Unauthorized from kubectl?* No access entry for your role, wrong cluster/region in kubeconfig, expired SSO session, or private endpoint not reachable (that is a timeout, not Unauthorized). Scenario 08.
- *aws-auth vs access entries?* Entries are IAM API calls, auditable, recoverable by an IAM admin even if Kubernetes is broken; aws-auth lived in the cluster.
- *IAM vs RBAC?* IAM answers who you are; RBAC/access policy answers what you may do.
