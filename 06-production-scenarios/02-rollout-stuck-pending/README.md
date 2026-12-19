# Scenario 02: Rolling update hangs with a Pending pod (topology spread + tainted control-plane)

> **Tools.** Open source: `kubectl describe`, `kube-scheduler` events, Karpenter (adds nodes when pods are Pending). Banks: managed node groups with capacity buffers, Dynatrace alerts on Pending pods. Interview line: "Pending is always the scheduler talking: read the FailedScheduling event, it names the exact rule."
> **Local vs EKS.** On EKS the same happens if a spread rule has no spare capacity in a zone. With Karpenter or Cluster Autoscaler a Pending pod can trigger a new node; with a hard spread rule the new node must be in the right zone.

This was a **real bug found in this lab** while testing scenario 01 (the chart had `DoNotSchedule` spread and 2 workers).

## 1. What users saw
Nothing at first: old pods kept serving. But the deploy never finished: `helm upgrade --wait` timed out ("Updated: 1/2") and `--atomic` rolled the release back after 90 s. The new pod sat in `Pending` forever.

## 2. How to break it
The chart (before the fix, commit `bfe7ac4`) had `topologySpreadConstraints` with `maxSkew: 1`, `whenUnsatisfiable: DoNotSchedule`, key `kubernetes.io/hostname`. Any change to the pod template triggers it. To reproduce today, remove the two lines `nodeTaintsPolicy` and `matchLabelKeys` from `templates/_helpers.tpl`, then:
```bash
# this is the exact command that exposed it in the lab (pod template changed by the memory values)
helm upgrade devops-bank devops-bank -n bank -f devops-bank/values-prod.yaml \
  --set api.resources.limits.memory=128Mi --set api.resources.requests.memory=128Mi --atomic --wait --timeout 90s
```
Observed: new pod `Pending`, release `failed`, then `Rollback to 5` (see `helm history`).

## 3. Investigate
```bash
kubectl -n bank get pods -l app=accounts-api      # new pod: 0/1 Pending
kubectl -n bank describe pod <pending-pod> | sed -n '/Events/,$p'
# Warning FailedScheduling  default-scheduler
#   0/3 nodes are available: 1 node(s) had untolerated taint(s),
#   2 node(s) didn't match pod topology spread constraints.
kubectl get nodes -o custom-columns=NAME:.metadata.name,TAINTS:.spec.taints[*].key
kubectl -n bank get deploy accounts-api -o yaml | grep -A8 topologySpread
kubectl describe nodes | grep -A6 "Allocated resources"      # rule out CPU/memory shortage (it was fine)
```
Reading it: the message splits the 3 nodes: the control-plane is excluded by its taint, the two workers by the spread rule. Resources were fine, so this is a *rule* problem, not a capacity problem.

## 4. Root cause
During a rolling update there are briefly 3 pods (2 old + 1 surge). With `DoNotSchedule`, the scheduler counts pods per node in the spread domains. The **tainted control-plane counted as a domain with 0 pods**, so placing a 3rd pod on a worker gave skew 2 - 0 = 2 > maxSkew 1. No node was allowed, so the pod stayed Pending, and the rollout stalled.

## 5. Fix (in the chart, `templates/_helpers.tpl`)
```yaml
nodeTaintsPolicy: Honor               # tainted nodes the pod cannot use do not count as domains
matchLabelKeys: [pod-template-hash]   # spread each ReplicaSet separately during a rollout
```
Then `./deploy-prod.sh`: the rollout completes (revision 9). Quick alternative: `whenUnsatisfiable: ScheduleAnyway` (soft rule), but then spread is not guaranteed.

## 6. Prevention
- Test a pod-template change (not only config/ingress changes) on every chart change: `helm upgrade --atomic --wait`.
- Know which nodes count for spread; use `nodeTaintsPolicy: Honor` and `matchLabelKeys` for any hard rule.
- Alert on pods Pending > 5 minutes. Keep spare capacity (surge needs room for 1 extra pod).
- `--atomic` saved us here: the failed release rolled back automatically and prod was never degraded.

## 7. Interview: 30-second answer
"A pod stuck in Pending means the scheduler can't place it, and `describe pod` gives the reason in the FailedScheduling event. Here the message said 2 nodes failed the topology spread rule. The cause was that the tainted control-plane counted as an empty domain, so during a rolling update the surge pod broke maxSkew. I fixed it with `nodeTaintsPolicy: Honor` and `matchLabelKeys` in the chart. `--atomic` rolled the failed release back, so users saw nothing."

## 8. Interview: commands to show
`kubectl get pods -o wide`, `kubectl describe pod` (Events), `kubectl get nodes -o ...taints`, `kubectl describe nodes` (Allocated resources), `kubectl get deploy -o yaml`, `helm history`.

## 9. Follow-up questions
- **Other reasons for Pending?** Not enough CPU/memory, taints without tolerations, nodeSelector/affinity mismatch, unbound PVC, quota exceeded, no nodes in the required zone.
- **DoNotSchedule vs ScheduleAnyway?** Hard rule (pod stays Pending) vs soft preference. Banks use hard rules for zone spread of critical services, with capacity to match.
- **Why not just use podAntiAffinity?** It works, but topology spread gives balanced N-way distribution and controlled skew.
- **maxSurge/maxUnavailable?** Rolling update parameters; the surge pod is exactly what exposed this.
- **Does the cluster autoscaler help?** It adds a node for a Pending pod, but only if a new node can satisfy the constraints.
