# Scenario 17: Node NotReady (a worker dies)

> **Tools.** Open source: node-problem-detector, Karpenter/Cluster Autoscaler (replace nodes), kube-state-metrics alerts (`kube_node_status_condition`). Banks: managed node groups with auto-repair, EKS node health, CloudWatch/Dynatrace alerts, runbooks for node replacement. Interview line: "Node failure is a when, not an if: replicas across nodes and zones are the answer."
> **Local vs EKS.** Local: `docker pause <node>` freezes the node container (kubelet stops reporting). On EKS: instance failure/AZ issue; Auto Scaling replaces the node; pods on it are rescheduled after the toleration period.

## 1. What users saw
During the detection window (about 40 s) some requests failed: **7 of 55 requests (13%) timed out** at t+11 s to t+45 s, then everything was 200 again, because the ingress was still sending traffic to pods on the dead node until the endpoints were updated.

## 2. How to break it
```bash
docker pause bank-prod-worker        # a node that does NOT host Postgres (see below)
# restore:
docker unpause bank-prod-worker
```

## 3. Investigate
```bash
kubectl get nodes                                       # bank-prod-worker NotReady (after ~40 s)
kubectl describe node bank-prod-worker | grep -A8 Conditions     # Ready/MemoryPressure/... Unknown: "Kubelet stopped posting node status."
kubectl get node bank-prod-worker -o jsonpath='{.spec.taints}'    # node.kubernetes.io/unreachable:NoSchedule and :NoExecute
kubectl -n bank get pods -o wide                        # pods on that node still SHOW Running (stale status!)
kubectl -n bank get endpointslice -l kubernetes.io/service-name=accounts-api   # those pods: ready=false -> no traffic
kubectl -n bank get pod <pod> -o jsonpath='{.spec.tolerations}'   # not-ready/unreachable tolerationSeconds: 300
```

## 4. Root cause
The node stopped posting heartbeats. After `node-monitor-grace-period` (40 s) the node controller marks it NotReady/Unknown, adds the `unreachable` taints and sets its pods' Ready condition to false (removes them from endpoints). Until then traffic still reaches dead pods. Pods are only **evicted and recreated elsewhere after 300 s** (the default toleration).

## 5. Fix
- Bring the node back (`docker unpause` here; on EKS the node group replaces it).
- If it stays dead, pods on it are rescheduled after 5 min (StatefulSets with local volumes are the exception, see scenario 19). To move faster: `kubectl drain` if reachable, or `kubectl delete node` (it re-registers) / force-delete pods (stateless only).
- Our Postgres node was **not** the one frozen, so the DB kept running. Freezing it would have meant a DB outage for 5+ minutes.

## 6. Prevention
- 2+ replicas per service on different nodes **and zones** (topology spread, PDB), enough spare capacity to absorb one node loss.
- Shorter `tolerationSeconds` for stateless apps (e.g. 30-60 s) so recovery is faster; readiness probes and ingress health checks with sensible timeouts/retries (`proxy_next_upstream`).
- Node auto-repair / replacement (managed node groups, Karpenter), alerts on NotReady > 1 min.
- Databases on RDS Multi-AZ, not on a single node's disk.

## 7. 30-second answer
"A NotReady node means the kubelet stopped heartbeating. After about 40 seconds the control plane taints it `unreachable` and marks its pods not-ready, which removes them from the Service. Before that, some requests still go to dead pods: we measured 7 of 55 requests failing in that window. Pods are evicted and rescheduled after 5 minutes by default. We survive it with multiple replicas across nodes and zones, spare capacity, and auto-repair; stateful workloads need replicated storage or a managed DB."

## 8. Commands to show
`kubectl get nodes`, `kubectl describe node`, `kubectl get pods -o wide`, `kubectl get endpointslice`, `kubectl get node -o jsonpath` (taints), `kubectl get events`.

## 9. Follow-up questions
- **Why do pods show Running on a dead node?** The kubelet can't update status; the API server keeps the last known state while Ready becomes false.
- **How to speed recovery?** Lower tolerationSeconds, fewer failed requests via retries and outlier detection; faster detection (kubelet/node-controller flags are not tunable on EKS).
- **Node NotReady with a healthy VM?** Kubelet down, container runtime down, disk/memory pressure, CNI failure, network partition.
- **Cordon vs drain vs delete?** Cordon = no new pods; drain = cordon + evict; delete node = remove the object.
- **What about StatefulSets?** Kubernetes won't start a second copy of a StatefulSet pod until the old one is known to be gone (at-most-one), unless forced.
