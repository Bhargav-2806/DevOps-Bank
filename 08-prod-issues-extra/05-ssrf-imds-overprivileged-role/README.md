# Extra 05: Stolen cloud role credentials via the metadata service (Capital One, 2019)

> **Source (real incident, a bank).** [Krebs on Security: What we can learn from the Capital One hack](https://krebsonsecurity.com/2019/08/what-we-can-learn-from-the-capital-one-hack/); US regulator OCC order: [$80 million penalty, Aug 2020](https://www.occ.treas.gov/news-issuances/news-releases/2020/nr-occ-2020-101.html). Technical write-up: [Snyk](https://snyk.io/es/blog/a-technical-analysis-of-the-capital-one-cloud-misconfiguration-breach/).
> **Tools.** Open source: Falco (runtime), Trivy/Checkov (misconfig scan), Kyverno/OPA. Banks: AWS **IAM Access Analyzer**, GuardDuty, Security Hub, Config rules, SCPs; IMDSv2 enforced. Interview line: "The attacker didn't break encryption; they walked through a door we left open: a too-powerful role."
> **Local vs EKS.** On EKS the same door is the **node role** reachable from any pod. Pair with [../../07-eks/02-iam-irsa-pod-identity.md](../../07-eks/02-iam-irsa-pod-identity.md) (IRSA/Pod Identity is the fix for the pod side).

## 1. What users saw
Customers saw nothing at first. Later: more than 100 million people's credit-application data exposed (Krebs: "more than 100 million"; widely reported 106 million). Result: legal cases and an **$80 million** regulator penalty. The OCC cited a "failure to establish effective risk assessment processes" before moving big IT operations to the public cloud.

## 2. How it happened (from the sources)
1. A **misconfigured web application firewall** (ModSecurity on EC2) could be tricked into making requests for the attacker: **SSRF**.
2. The attacker pointed it at the **EC2 metadata service** (`169.254.169.254`), which hands out temporary credentials of the instance's IAM role.
3. That role was **too powerful**: it could list and read S3 buckets that it had no business reading.
4. Data was copied out with those credentials.
(The metadata v1 API answered any simple GET. AWS later added **IMDSv2**, which needs a session token and defeats simple SSRF.)

## 3. Investigate (what you would check in your own account)
```bash
# Can pods reach node credentials?
kubectl run t --rm -it --image=curlimages/curl --restart=Never -- curl -s -m 2 http://169.254.169.254/latest/meta-data/iam/security-credentials/
# Is IMDSv2 required, hop limit 1?
aws ec2 describe-instances --query 'Reservations[].Instances[].[InstanceId,MetadataOptions.HttpTokens,MetadataOptions.HttpPutResponseHopLimit]'
aws iam simulate-principal-policy --policy-source-arn <role-arn> --action-names s3:ListBucket s3:GetObject --resource-arns arn:aws:s3:::*
aws accessanalyzer list-findings --analyzer-arn <arn>
# CloudTrail: who listed buckets with this role?
aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=ListBuckets
```

## 4. Root cause
Three small failures in a row: (1) an app-layer hole (SSRF), (2) metadata credentials reachable with a simple request, (3) a role with far more S3 access than needed. Remove any one of them and the attack stops or is small.

## 5. Fix
Revoke the role sessions (IAM "revoke older sessions" deny policy), rotate anything the role could reach, fix the WAF config, enforce IMDSv2 with hop limit 1, cut the role down to named buckets, enable detection, notify the regulator within the required time.

## 6. Prevention (EKS and bank view)
- `HttpTokens=required` and `HttpPutResponseHopLimit=1` on node launch templates, so containers cannot reach IMDS.
- Pods get **their own** narrow role (IRSA / Pod Identity), never the node role. A NetworkPolicy egress rule blocking `169.254.169.254` also helps.
- Least privilege plus **permission boundaries / SCPs**; S3 Block Public Access; bucket policies naming the allowed role.
- GuardDuty (flags credential use from unusual IPs), CloudTrail data events on sensitive buckets, alerts on mass `GetObject`.
- Data classification: encrypt with KMS keys whose policy needs a *second* grant, so a role with S3 read but no KMS access gets nothing.

## 7. Interview: 30-second answer
"Capital One 2019: SSRF on a misconfigured WAF let an attacker query the EC2 metadata service and get the instance role's credentials; the role could read far too many S3 buckets. It cost an $80M regulatory penalty. On EKS I make the same attack hard in three places: IMDSv2 with hop limit 1 so pods can't reach node credentials, IRSA/Pod Identity so each pod has a tiny role, and detection with GuardDuty and CloudTrail."

## 8. Interview: commands to show
```bash
aws ec2 modify-instance-metadata-options --instance-id <id> --http-tokens required --http-put-response-hop-limit 1
kubectl get sa -n bank -o yaml | grep eks.amazonaws.com/role-arn
kubectl get networkpolicy -n bank
aws iam get-role --role-name <role> --query Role.AssumeRolePolicyDocument
```

## 9. Likely follow-ups
- **Why does a pod reach node credentials?** The metadata IP is routable from the node's network namespace; hop limit 2 (the default for some setups) lets containers through. Hop limit 1 plus IMDSv2 blocks it.
- **IRSA or Pod Identity?** Both give per-pod roles; Pod Identity is simpler (no OIDC trust per cluster).
- **How would you know it happened?** CloudTrail shows the role calling `ListBuckets`/`GetObject` from a non-AWS IP; GuardDuty has a finding for instance credentials used outside AWS.
