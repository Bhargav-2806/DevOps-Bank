# Scenario 06: Pending pod (not enough CPU/memory in the cluster)

> **Tools.** Open source: Cluster Autoscaler, Karpenter, kube-capacity, Goldilocks (right-sizing). Banks: AWS managed node groups with capacity planning + Karpenter/EKS Auto Mode, Dynatrace capacity reports. Interview line: "Requests, not usage, decide scheduling, so over-requested pods strand capacity."
> **Local vs EKS.** On EKS Karpenter/Cluster Autoscaler would add a node for a Pending pod (if the request fits some instance type); here there are 2 fixed workers.

## 1. What users saw
Nothing (15/15 = 200). A rollout stalled, new pod `Pending`.

## 2. How to break it
```bash
helm upgrade devops-bank devops-bank -n bank -f devops-bank/values-prod.yaml \
  --set api.resources.requests.memory=8Gi --set api.resources.limits.memory=8Gi --timeout 20s
```

## 3. Investigate
```bash
kubectl -n bank get pods -l app=accounts-api          # new pod 0/1 Pending (no node assigned)
kubectl -n bank describe pod <pending> | sed -n '/Events/,$p'
#  FailedScheduling: 0/3 nodes are available: 1 node(s) had untolerated taint(s), 2 Insufficient memory.
kubectl get nodes -o custom-columns=NODE:.metadata.name,ALLOC_MEM:.status.allocatable.memory   # ~5Gi per node
kubectl describe nodes | grep -A8 "Allocated resources"     # what is already requested
kubectl top nodes                                          # actual usage (different from requests!)
```
Read the message per node: control-plane = taint (not allowed), workers = `Insufficient memory`.

## 4. Root cause
The pod asked for 8Gi but each node only has about 5Gi allocatable. The scheduler places pods by **requests**, not by real usage, so no node qualifies and the pod stays Pending.

## 5. Fix
`helm rollback` (done). Real fix: right-size the request from measurements (`kubectl top`, Prometheus p95), or add capacity (more/larger nodes) if the demand is real.

## 6. Prevention
- ResourceQuota/LimitRange in the namespace (max per container) so a typo of 8Gi is rejected at admission.
- CI check on values (max request) + review; Goldilocks/VPA recommendations for sizing.
- Autoscaling nodes (Karpenter) + alert on pods Pending > 5 min.
- Keep headroom for rolling-update surge and for losing one node.

## 7. 30-second answer
"Pending means the scheduler could not place the pod, and the FailedScheduling event says why. Here two workers had Insufficient memory because the release requested 8Gi against about 5Gi per node; the control-plane was excluded by its taint. Scheduling uses requests, not usage. I rolled back, then right-size from metrics, and add a LimitRange/ResourceQuota plus Pending alerts so it never reaches prod."

## 8. Commands to show
`kubectl describe pod`, `kubectl get nodes -o custom-columns=...allocatable`, `kubectl describe nodes | grep -A8 Allocated`, `kubectl top nodes`, `helm rollback`.

## 9. Follow-up questions
- **Other Pending causes?** Taints/tolerations, nodeSelector/affinity, topology spread (scenario 02), unbound PVC (scenario 19), quota exceeded, no zone capacity.
- **Request vs limit?** Request = scheduling guarantee; limit = ceiling (memory kill, CPU throttle).
- **Node has free RAM but pod is Pending?** Requests already allocated, not used memory.
- **What does Karpenter do?** Sees Pending pods, launches a right-sized node; cannot help if the request is bigger than any instance.
- **Preemption?** PriorityClass can evict lower-priority pods to place a critical one.
