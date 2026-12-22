# EKS Scenario 02: IRSA / Pod Identity AccessDenied

> **NOT RUN: no AWS access. Outputs below are illustrative.**
> **Tools.** Open source: Vault K8s auth, External Secrets Operator, `iam-policy-simulator` (aws cli). Banks: IRSA / Pod Identity + least-privilege IAM, CloudTrail, IAM Access Analyzer. Interview line: "AccessDenied is always one of three things: wrong identity, wrong trust, wrong permission. Find the identity first."
> **Local vs EKS.** KIND has no AWS identity; the DB password is a K8s Secret. On EKS the API reads it from Secrets Manager. See [../../02-iam-irsa-pod-identity.md](../../02-iam-irsa-pod-identity.md).

## 1. What users saw
After a release that reads the DB password from Secrets Manager, `accounts-api` pods CrashLoop or readiness fails; `/api/accounts` returns 502.

## 2. How to break it (AWS)
Pick one:
```bash
# a) trust policy names the wrong ServiceAccount
aws iam update-assume-role-policy --role-name bank-prod-accounts-api --policy-document file://trust-wrong-sa.json   # sub: system:serviceaccount:bank:accounts-apii
# b) SA annotation missing / wrong role ARN
kubectl -n bank annotate sa accounts-api eks.amazonaws.com/role-arn- --overwrite
# c) policy resource ARN typo (bank/prod/db-* vs bank/prd/db-*)
```
Then `kubectl -n bank rollout restart deploy/accounts-api` (IRSA is injected only at pod creation).

## 3. Investigate (illustrative)
```bash
kubectl -n bank logs deploy/accounts-api | grep -i -E "AccessDenied|not authorized|WebIdentity"
# software.amazon.awssdk...StsException: Not authorized to perform sts:AssumeRoleWithWebIdentity (Status Code: 403)
#   or: User: arn:aws:sts::111122223333:assumed-role/bank-nodes-role/i-0abc is not authorized to perform: secretsmanager:GetSecretValue
kubectl -n bank get sa accounts-api -o yaml | grep role-arn            # annotation present and correct?
kubectl -n bank exec deploy/accounts-api -- env | grep AWS_             # AWS_ROLE_ARN, AWS_WEB_IDENTITY_TOKEN_FILE present?
kubectl -n bank exec <pod> -- aws sts get-caller-identity               # (debug pod with aws cli) which identity?
aws iam get-role --role-name bank-prod-accounts-api --query Role.AssumeRolePolicyDocument
aws eks describe-cluster --name bank-prod --query cluster.identity.oidc.issuer
aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=AssumeRoleWithWebIdentity --max-results 5
```
Read the **identity in the error message**:
- `assumed-role/<node role>` = the pod did **not** get its own role (no annotation, pod not restarted, webhook off, SDK too old): it fell back to the node role through IMDS.
- `Not authorized to perform sts:AssumeRoleWithWebIdentity` = trust policy mismatch (sub/aud/provider ARN).
- `assumed-role/bank-prod-accounts-api ... not authorized to perform secretsmanager:GetSecretValue on ...` = identity fine, **permission policy** wrong (or KMS key policy for the secret).

## 4. Root cause (per variant)
a) trust `sub` did not match `system:serviceaccount:<namespace>:<sa>`; b) pods created before the annotation, or annotation missing; c) the identity policy allowed a different resource ARN (or the secret's KMS key lacks `kms:Decrypt` for the role).

## 5. Fix
Correct the trust/annotation/policy in Terraform (never by hand), apply, then **restart the pods**: `kubectl -n bank rollout restart deploy/accounts-api` (Helm: bump a checksum annotation). Verify `aws sts get-caller-identity` shows the role, then the app's readiness turns green.

## 6. Prevention
- Role + SA + policy created together in one Terraform module; trust `sub` built from the same variables as the Helm SA name.
- Smoke test in the pipeline: a Job using the SA calls `sts get-caller-identity`.
- Least privilege with exact secret ARN; IAM Access Analyzer; alert on `AccessDenied` events in CloudTrail.
- Block pod access to node role: IMDSv2 with hop limit 1.
- Prefer Pod Identity for new clusters: no OIDC trust edits per cluster.

## 7. Interview: 30-second answer
"I first find which identity the pod actually used, from the error text or `sts get-caller-identity`. If it is the node role, the pod never got its IRSA credentials: annotation missing or pod started before it, so I fix and restart. If it is `AssumeRoleWithWebIdentity` denied, I compare the trust policy's `sub` with `system:serviceaccount:namespace:sa` and the OIDC provider. If the identity is right, it is the permission policy or the KMS key policy. CloudTrail shows the denied call."

## 8. Interview: commands to show
`kubectl get sa -o yaml`, `kubectl exec ... env | grep AWS_`, `aws sts get-caller-identity`, `aws iam get-role` (trust), `aws iam simulate-principal-policy`, CloudTrail `lookup-events`.

## 9. Interview: likely follow-ups
- **Why restart needed?** The webhook mutates pods only at creation.
- **Pod Identity version of this problem?** Association missing/wrong namespace or SA name, agent DaemonSet not running on the node, SDK too old (needs container credentials support).
- **How do you find the OIDC issuer?** `aws eks describe-cluster --query cluster.identity.oidc.issuer`; must match the IAM OIDC provider.
- **Why not give the node role the permission?** Every pod on the node would get it.
- **Secret exists but still denied?** Resource policy on secret, KMS key policy, or SCP at org level.
