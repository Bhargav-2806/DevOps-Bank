# 07. Scaling nodes on EKS: Karpenter (and Cluster Autoscaler)

> **Status: theory + code. Nothing run on AWS. Outputs illustrative.**
> **Tools.** Open source: **Karpenter** (CNCF Kubernetes SIG, AWS-built), Cluster Autoscaler, KEDA (pod scaling on events). Banks: Karpenter or Cluster Autoscaler on managed node groups; EKS Auto Mode when they want AWS to run it. Interview line: "HPA scales pods, Karpenter/Cluster Autoscaler scales nodes. HPA without node scaling just makes Pending pods."
> **Local vs EKS.** KIND has a fixed 2 workers: scenario 06 (Pending, no capacity) is a dead end. On EKS, a Pending pod is a **signal to add a node**.

## The chain
`load up -> HPA adds pods (14) -> no room -> pods Pending (06) -> Karpenter sees Pending pods -> launches an EC2 node that fits them -> pods schedule`

## Cluster Autoscaler vs Karpenter
| | Cluster Autoscaler | Karpenter |
|---|---|---|
| Unit | Node group (ASG) with fixed instance type(s) | Any instance type that fits the pods |
| Speed | Minutes (ASG + scan interval) | About 1 minute, direct EC2 `RunInstances` |
| Cost | Packing only inside the group types | Picks cheapest fitting type, **consolidates** (replaces/removes underused nodes) |
| Config | Many node groups | `NodePool` + `EC2NodeClass` |
| Risk | Slow, group sprawl | Consolidation can evict pods: needs PDBs and budgets |

## Objects (v1 API)
- **EC2NodeClass**: the AWS part: AMI (pin it), subnets and security groups (found by tag `karpenter.sh/discovery`), node IAM role, disks, IMDS settings.
- **NodePool**: the scheduling part: allowed instance types/zones/capacity (on-demand vs Spot), **limits** (budget ceiling), **disruption** policy (consolidation, `expireAfter`, budgets).
- Full file: [code/karpenter-nodepool.yaml](code/karpenter-nodepool.yaml).

## Bank-style choices
- **On-demand** for prod (Spot can be reclaimed with 2 minutes' notice: only for batch/non-prod).
- `limits` so a bug (an HPA at max, an infinite loop) cannot launch 500 nodes.
- `expireAfter: 720h`: nodes are replaced monthly so they pick up the latest patched AMI. Pin the AMI version and roll it on purpose.
- **Disruption budgets**: max 10% of nodes at once, none during market hours (see the cron in the file).
- Karpenter controller runs on the small managed node group (not on a node it manages).
- Workloads must declare **resource requests** (the chart does): Karpenter sizes nodes from requests. No requests = wrong sizing.
- Workloads that must not be moved: `karpenter.sh/do-not-disrupt: "true"` annotation; PDBs protect availability (our chart already has them).
- IAM: controller role (EC2 launch, pass role, SQS) via Pod Identity/IRSA + node role; SQS interruption queue for Spot/health events.

## Commands
```bash
# ILLUSTRATIVE
kubectl get nodepool,ec2nodeclass,nodeclaim
kubectl get nodeclaim -o wide                       # NAME TYPE ZONE CAPACITY READY
kubectl -n kube-system logs deploy/karpenter | tail # "found provisionable pod(s)", "launched nodeclaim", "disrupting nodeclaim(s) via consolidation"
kubectl describe nodepool bank-default | grep -A5 Limits
kubectl get pods -A --field-selector=status.phase=Pending
```

## How to explain in an interview
**30-second answer.** "HPA scales pods; Karpenter scales nodes. When pods go Pending because no node fits their requests, Karpenter reads the requests, picks a suitable EC2 instance from the NodePool constraints and launches it in about a minute, then later consolidates underused nodes. In a bank I constrain it: on-demand only, instance families, a CPU/memory limit, pinned AMI, node expiry for patching, and disruption budgets with PDBs so consolidation never hurts availability."

**Commands to show.** `kubectl get nodepool,nodeclaim`, Karpenter logs, `kubectl describe pod` (Events: "Nominated" / FailedScheduling), `kubectl get nodes -L karpenter.sh/nodepool,node.kubernetes.io/instance-type,topology.kubernetes.io/zone`.

**Likely follow-ups**
- *Pods Pending but Karpenter does nothing?* No matching NodePool (taints/tolerations, requirements vs nodeSelector), `limits` reached, IAM/subnet-tag problem, ICE (insufficient capacity), IP exhaustion. Scenario 04.
- *Karpenter vs Cluster Autoscaler?* Table above.
- *How do you avoid disruption?* PDB, `do-not-disrupt`, budgets/schedules, `terminationGracePeriodSeconds`, graceful shutdown.
- *Spot in a bank?* Not for payments/customer-facing; ok for batch or non-prod, with interruption handling.
- *What is EKS Auto Mode?* AWS runs Karpenter-like node management, LB and storage add-ons for you: less control, less toil. Check regulator/audit acceptance.
