# 08-prod-issues-extra: real, sourced incidents beyond phases 06 and 07

Phases 06 (KIND scenarios) and 07 (EKS scenarios) cover pod states, probes, DNS, NetworkPolicy, Ingress, HPA, Helm pending-upgrade, secret rotation, node and storage problems, VPC CNI, IRSA, NLB/ALB, Karpenter, ECR auth, EBS AZ, EKS upgrades and access entries. **Nothing here repeats those.** Each file here starts from a real incident or advisory (links in the file), then uses the same 9-part format as 06 (what users saw, how it happened, investigate, root cause, fix, prevention, 30-second answer, commands, follow-ups).

> Most of these cannot be reproduced on KIND, so "investigate" commands are the ones you would run; none were executed here and none have captured output. Facts come from the linked sources only; where I could only read a secondary summary or a retelling, the file says so. This is a **curated set (12)**, not an exhaustive list of banking incidents.

| # | Topic | Area | Real incident | Bank angle |
|---|---|---|---|---|
| [01](01-os-autoupdate-kills-cni-routes) | OS auto-update deletes CNI routes on all nodes | K8s, AWS nodes | Datadog, Mar 2023 (27 h) | change control, immutable AMIs |
| [02](02-upgrade-hidden-label-dependency) | K8s upgrade removes label an undocumented config used, no rollback | K8s / EKS upgrade | Reddit, Mar 2023 (>5 h) | rehearsal, config in git, tested restore |
| [03](03-monzo-service-discovery-cascade) | Service discovery fails, mass restart makes it worse | K8s | Monzo (a bank), Oct 2017 | rolling change, version matrix |
| [04](04-aws-regional-dependency-dns) | Regional AWS outage: running works, new capacity fails | AWS | us-east-1, Oct 2025 (~15 h) | DR, RTO/RPO, headroom |
| [05](05-ssrf-imds-overprivileged-role) | SSRF steals role credentials from metadata service | AWS security | Capital One, 2019 ($80M) | IMDSv2, least privilege, IRSA |
| [06](06-ci-action-supply-chain) | Compromised GitHub Action leaks CI secrets | CI/CD | tj-actions, Mar 2025 | SHA pinning, OIDC, environments |
| [07](07-ingress-admission-rce) | Critical RCE in ingress admission webhook | K8s / Helm | IngressNightmare, Mar 2025 | patch SLA, NetworkPolicy, RBAC |
| [08](08-partial-deploy-knight-capital) | Partial manual deploy wakes old code | CI/CD, Helm | Knight Capital, 2012 ($460M) | `--atomic`, digests, kill switch |
| [09](09-untested-backups-data-loss) | Backups never restore-tested, data lost | AWS data, integrity | GitLab, Jan 2017 | RDS PITR, vault lock, restore drills |
| [10](10-dockerhub-rate-limit) | Registry rate limit blocks pod starts | Docker | Docker Hub limits, Nov 2020 | ECR mirror, admission policy |
| [11](11-runc-container-escape) | Container escape through the runtime | Docker, EKS nodes | runc CVE-2024-21626, Jan 2024 | AMI patching, sandboxing |
| [12](12-helm-release-too-large) | Helm release Secret over 1 MiB | Helm | recurring (not one outage) | chart size CI check |

## Order to study
Interview favourites first: **08, 05, 04, 06** (story + a clear lesson), then **01, 02, 03** (cluster operations), then **09, 07, 10, 11, 12**.

## How to tell any of these stories in an interview (the pattern)
1. One sentence: who, when, how long, what the impact was.
2. The chain: trigger, then the hidden weakness, then why it spread.
3. What you'd check first (2-3 commands).
4. The control that would have stopped it, mapped to this project (`--atomic`, PDB, NetworkPolicy, ECR, IRSA, restricted Pod Security).
5. Be honest: "I know this from the public post-mortem, not from running it."
