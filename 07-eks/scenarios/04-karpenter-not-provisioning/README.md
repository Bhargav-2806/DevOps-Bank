# EKS Scenario 04: Pods Pending and Karpenter is not launching nodes

> **NOT RUN: no AWS access. Outputs below are illustrative.**
> **Tools.** Open source: Karpenter, Cluster Autoscaler, KEDA. Banks: Karpenter (or CA on managed node groups), EKS Auto Mode, cost tools (Kubecost/Cloud Intelligence). Interview line: "Scale-out needs three things to line up: the pod's constraints, the NodePool's constraints, and AWS capacity/permissions."
> **Local vs EKS.** On KIND scenario 06 ends with "no room". On EKS a Pending pod should trigger a new node; this scenario is when it doesn't. See [../../07-karpenter-autoscaling.md](../../07-karpenter-autoscaling.md).

## 1. What users saw
Salary day load: HPA scaled `accounts-api` to 4, two pods stayed `Pending`, response times degraded and the HPA kept showing `TARGETS 95%/70%`. No new node appeared for 20 minutes.

## 2. How to break it (AWS)
```bash
# a) NodePool limit reached
kubectl patch nodepool bank-default --type=merge -p '{"spec":{"limits":{"cpu":"8"}}}'
# b) pod asks for something the NodePool can't provide
kubectl -n bank patch deploy accounts-api --type=json -p '[{"op":"add","path":"/spec/template/spec/nodeSelector","value":{"karpenter.sh/capacity-type":"spot"}}]'
# c) request bigger than any allowed instance (e.g. memory 600Gi)   d) ec2:RunInstances denied / subnet tag missing
```

## 3. Investigate (illustrative)
```bash
kubectl get pods -A --field-selector=status.phase=Pending
kubectl -n bank describe pod accounts-api-xxxx
# Warning FailedScheduling  default-scheduler  0/3 nodes are available: 3 Insufficient cpu, ... (nodes tainted CriticalAddonsOnly)
kubectl -n kube-system logs deploy/karpenter | tail -30
# a) "skipping, nodepool limits exceeded"                      -> NodePool limits
# b) "incompatible with nodepool 'bank-default', no instance type satisfied resources/requirements"  -> constraints mismatch
# d) "creating instance, ... UnauthorizedOperation / InsufficientInstanceCapacity / no subnets found"  -> IAM / ICE / tags
kubectl get nodepool,nodeclaim,ec2nodeclass
kubectl describe nodepool bank-default | grep -A4 -i -E "limits|resources"
kubectl describe ec2nodeclass bank-default | grep -A6 -i status     # subnets/SGs/AMIs resolved?
```
Decision tree: no log line about the pod -> pod not seen (not Pending for scheduling reasons? Check **taints/affinity** on the pod); "incompatible" -> compare pod requests/selectors/tolerations vs NodePool requirements; "limits exceeded" -> raise the limit; EC2 error -> IAM, subnets, quotas, capacity; nodeclaim created but node never `Ready` -> bootstrap/AMI/role/IP exhaustion (scenario 01).

## 4. Root cause (per variant)
a) NodePool `limits.cpu` was hit; b) the pod's nodeSelector excluded the only allowed capacity type (on-demand), so no NodePool was compatible; c) request exceeded any allowed instance; d) the controller's IAM role/instance profile or subnet discovery tag was broken, or the AZ had no capacity (ICE) and instance types were too narrow.

## 5. Fix
Raise the limit (with change approval), remove/adjust the pod constraint, or widen NodePool requirements (more instance families/AZs). For IAM/subnets, fix Terraform. For quota: raise the EC2 vCPU service quota. Confirm: `kubectl get nodeclaim -w` shows a new claim, node `Ready`, pods `Running`.

## 6. Prevention
- Alert on **Pending pods > 2 minutes** and on `karpenter_nodepools_usage` vs limit (percentage).
- Limits sized with headroom but still a cost safety net; flexible requirements (many instance types, 3 AZs).
- Resource requests on every pod (already in the chart) and sane sizes.
- Pre-scale before known peaks (month-end, salary day): lower HPA `minReplicas`, or a low-priority "pause" overprovisioning Deployment.
- Service quotas monitored; keep the Karpenter controller on a system node group.

## 7. Interview: 30-second answer
"Pending pods with no new node means Karpenter either can't or won't launch. I read the pod's FailedScheduling event, then the Karpenter logs. They say exactly why: NodePool limits exceeded, no instance type satisfies the pod's requests and selectors, or an EC2 error such as capacity, permission, or subnet discovery. I fix the constraint or limit through Terraform/Helm, and add an alert on Pending pods and NodePool usage so we know before a peak."

## 8. Interview: commands to show
`kubectl get pods -A --field-selector=status.phase=Pending`, `kubectl describe pod`, `kubectl -n kube-system logs deploy/karpenter`, `kubectl get nodepool,nodeclaim`, `kubectl describe nodepool`.

## 9. Interview: likely follow-ups
- **Cluster Autoscaler equivalent?** CA logs "pod didn't trigger scale-up (no node group fits / max size reached)"; similar thinking, node-group based.
- **InsufficientInstanceCapacity?** Allow more instance types/AZs; ICE is why flexible requirements matter. Capacity reservations for critical workloads.
- **Node launched but pods still Pending?** Taints without tolerations, volume AZ mismatch (scenario 06), IP exhaustion.
- **How do you make scale-out faster?** Smaller images/image cache, overprovisioning pause pods, pre-scaling on schedule, keep HPA reaction time low.
- **Does HPA scale when pods are Pending?** HPA only changes replicas; with no node capacity new replicas stay Pending: node scaling is a separate layer.
