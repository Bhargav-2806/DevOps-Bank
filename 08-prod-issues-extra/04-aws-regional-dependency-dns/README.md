# Extra 04: One AWS region has a bad day (us-east-1, DynamoDB DNS, October 2025)

> **Source (real incident).** AWS's own summary: [Post-Event Summary, 19-20 Oct 2025](https://aws.amazon.com/message/101925). Press on bank impact: [ppc.land](https://ppc.land/amazon-outage-breaks-the-internet-snapchat-fortnite-banks-go-dark/).
> **Tools.** Open source: Chaos Mesh / Litmus (failure drills), Velero. Banks: **multi-AZ always, multi-region for tier-1 services**, Route 53 health-checked failover, AWS Fault Injection Service for drills; RBI expects tested BCP/DR. Interview line: "Multi-AZ protects from a building, multi-region protects from a region, and a region failure usually kills the *control plane* first."
> **Local vs EKS.** No local equivalent. EKS pods already running kept running; what broke was **creating new things** (new nodes, new pods, new LBs, new tokens).

## 1. What users saw
Apps and websites across the internet failed, including **banks and payment apps** in some countries. For AWS customers: errors from DynamoDB, then EC2 launches failing, Lambda, ECS/EKS/Fargate, STS and NLB health problems, for about **15 hours** in total (AWS timeline: from 11:48 PM PDT 19 Oct to about 2:20 PM PDT 20 Oct).

## 2. How it happened (from AWS's summary)
1. A **race condition** in DynamoDB's automated DNS management: an old DNS plan overwrote a newer one, so the regional endpoint `dynamodb.us-east-1.amazonaws.com` ended up with an **empty DNS record**. Automation could not repair it, so people had to.
2. Services that depend on DynamoDB inside AWS broke. EC2's internal manager (DWFM) lost its leases: **new instance launches failed** even after DynamoDB came back, until engineers restarted it and a backlog drained.
3. NLB health checks failed on new instances whose network state had not propagated, so NLB kept removing nodes from DNS.
Key lesson: recovery of the *dependency* is not recovery of *you*; there is a long tail.

## 3. Investigate (what you would run)
```bash
aws health describe-events --region us-east-1 --filter eventStatusCodes=open     # AWS Health API
kubectl get nodes; kubectl get pods -A | grep -v Running
kubectl -n karpenter logs deploy/karpenter | tail -50       # InsufficientCapacity / launch errors
dig +short dynamodb.us-east-1.amazonaws.com                 # empty answer = DNS problem, not your app
aws sts get-caller-identity --region us-east-1               # token service healthy?
aws elbv2 describe-target-health --target-group-arn <arn>
```

## 4. Root cause (for us)
Not "AWS broke", but **our hidden dependency on a single region**: new-capacity creation, IAM/STS tokens, DNS and secrets all pointed at us-east-1, and our design assumed those calls always work.

## 5. Fix (during the event)
- **Do not scale in or deploy**: running pods are fine; every deploy needs new nodes/tokens that may fail.
- Pause pipelines, keep existing capacity, freeze Karpenter consolidation.
- Fail over **only if the DR path was rehearsed**; otherwise a rushed failover causes more damage (data integrity: split brain on the database).
- Communicate: status page, regulator notification clock (check RBI incident-reporting rules).

## 6. Prevention
- Over-provision for the critical path (headroom, no scale-to-zero on payments), so a launch failure is survivable.
- Tier-1 services: second region, data replication tested (Aurora Global / DynamoDB global tables), Route 53 failover with health checks.
- Don't depend on `us-east-1` for global services unnecessarily (IAM, CloudFront and Route 53 control planes live there): know which APIs you need *during* an outage and use data-plane operations.
- Game days with AWS FIS: break DNS to a dependency, block launches.
- Retries with jitter and circuit breakers, so recovery is not a stampede.

## 7. Interview: 30-second answer
"In October 2025 us-east-1 had a DynamoDB DNS failure caused by an automation race condition; it then cascaded to EC2 launches, NLB and Lambda for about fifteen hours and affected banks. What I take from it: running workloads kept going but creating anything new failed. So we keep headroom, avoid deploys and scale-down in an incident, run tier-1 services in a second region with a rehearsed failover, and drill it with Fault Injection Service."

## 8. Interview: commands to show
```bash
aws health describe-events --filter eventStatusCodes=open
aws fis list-experiment-templates                              # failure drills
aws route53 get-health-check-status --health-check-id <id>
kubectl get pdb,hpa -n bank; kubectl top nodes
```

## 9. Likely follow-ups
- **Multi-AZ vs multi-region?** AZ failure = one datacentre group; region failure = control plane + shared services. Multi-AZ is baseline; multi-region costs more and is for the services where RTO/RPO demand it.
- **RTO and RPO for a bank?** Payments: RTO minutes, RPO near zero (sync/near-sync replication); statements: hours. Say you tie the design to these numbers.
- **Why did EKS apps still serve?** Data plane (pods, kube-proxy, VPC CNI) works without the AWS APIs; only anything needing new capacity or new tokens broke.
