# EKS Scenario 08: "You must be logged in to the server (Unauthorized)" / Forbidden

> **NOT RUN: no AWS access. Outputs below are illustrative.**
> **Tools.** Open source: Kubernetes RBAC, `kubectl auth can-i`, `rbac-tool`. Banks: SSO (IAM Identity Center/Okta) to IAM roles to EKS access entries, CyberArk for break-glass. Interview line: "Unauthorized means EKS doesn't know who you are, Forbidden means it knows you but RBAC says no."
> **Local vs EKS.** KIND kubeconfig = admin. On EKS identity is IAM. See [../../09-access-entries-and-security.md](../../09-access-entries-and-security.md).

## 1. What users saw
A new on-call engineer ran `kubectl get pods -n bank` and got `error: You must be logged in to the server (Unauthorized)`. Another got `Forbidden` on `kubectl logs`. A third got timeouts.

## 2. How to break it (AWS)
```bash
aws eks delete-access-entry --cluster-name bank-prod --principal-arn arn:aws:iam::111122223333:role/bank-oncall        # Unauthorized
aws eks update-kubeconfig --name bank-prod-dr --region ap-south-1          # wrong cluster in kubeconfig
# Forbidden: only AmazonEKSViewPolicy but user tries `kubectl delete pod` / `exec`
```

## 3. Investigate (illustrative)
```bash
aws sts get-caller-identity                              # which IAM identity am I? expired SSO session?
aws eks get-token --cluster-name bank-prod | head -c 80  # token works?
kubectl config current-context; kubectl config view --minify | grep -E "server|cluster"
aws eks list-access-entries --cluster-name bank-prod     # is my role there?
aws eks list-associated-access-policies --cluster-name bank-prod --principal-arn <role-arn>
kubectl auth can-i get pods -n bank                      # yes/no (Forbidden case)
kubectl auth can-i --list -n bank
```
| Symptom | Meaning |
|---|---|
| `Unauthorized` | token fine but **no access entry / not in aws-auth** for the role |
| `Forbidden: User "arn:..." cannot list pods` | known identity, **RBAC/access policy** lacks the verb or namespace |
| `Unable to connect to the server: dial tcp ... i/o timeout` | **private endpoint** not reachable: not on VPN/VPC, or SG on the endpoint |
| `The security token included in the request is expired` | SSO session expired: `aws sso login` |
| `no such host` | wrong region/cluster, or private DNS from outside the VPC |

## 4. Root cause
The IAM role had no access entry in `bank-prod` (or was removed), so authentication succeeded in AWS but the cluster had no mapping. For Forbidden: the associated access policy was view-only and scoped to a namespace.

## 5. Fix
```bash
aws eks create-access-entry --cluster-name bank-prod --principal-arn arn:aws:iam::111122223333:role/bank-oncall
aws eks associate-access-policy --cluster-name bank-prod --principal-arn arn:aws:iam::111122223333:role/bank-oncall \
  --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSEditPolicy --access-scope type=namespace,namespaces=bank
```
Through the Terraform `access_entries` + PR approval, not by hand (hand fix only as break-glass, logged).

## 6. Prevention
- Access entries in Terraform; one role per team; review quarterly; SSO group to role mapping.
- Documented onboarding check (`kubectl auth can-i` smoke test).
- Break-glass admin role with alerts; no IAM users or static keys; creator admin permission removed.
- Private endpoint reachability documented (VPN/bastion) so a timeout is not mistaken for an auth problem.

## 7. Interview: 30-second answer
"I distinguish the failure by message. `Unauthorized` means EKS doesn't map my IAM role, so I check `sts get-caller-identity` and the cluster's access entries. `Forbidden` means authenticated but not allowed, so I check the access policy or RBAC with `kubectl auth can-i`. A timeout means the private endpoint isn't reachable. The fix is an access entry with the right policy scope, added through Terraform and a reviewed PR."

## 8. Interview: commands to show
`aws sts get-caller-identity`, `aws eks list-access-entries`, `aws eks list-associated-access-policies`, `kubectl auth can-i --list`, `kubectl config current-context`.

## 9. Interview: likely follow-ups
- **Unauthorized vs Forbidden?** Authentication vs authorization.
- **Locked out of the cluster?** Access entries are IAM API calls: an IAM admin can add one without kubectl access (unlike aws-auth ConfigMap).
- **Who is admin by default?** The cluster creator unless bootstrap admin is disabled. Remove it after setup.
- **Per-namespace access?** Access policy with `namespace` scope, or entry mapped to Kubernetes groups with RoleBindings.
- **How is access audited?** CloudTrail (IAM/EKS API) and EKS audit logs (kubectl actions).
