# Scenario 18: Zero-downtime node maintenance (cordon + drain + PDB)

> **Tools.** Open source: `kubectl drain`, PodDisruptionBudgets, Karpenter disruption budgets, descheduler (rebalance). Banks: managed node group rolling updates (EKS), patch windows with change tickets, node AMI upgrade runbooks. Interview line: "A PDB turns 'drain the node' from an outage into a controlled rollout."
> **Local vs EKS.** On EKS managed node group updates cordon/drain each node respecting PDBs (and a 15-min limit; a too-strict PDB blocks the upgrade). Karpenter drift/consolidation drains nodes the same way.

## 1. What users saw
Nothing. **60 of 60 requests returned 200** while a whole worker was drained.

## 2. How to run it
```bash
kubectl get pdb -n bank                                  # accounts-api / netbanking-ui: minAvailable 1
kubectl cordon bank-prod-worker                          # no NEW pods land here
kubectl drain bank-prod-worker --ignore-daemonsets --delete-emptydir-data   # evicts pods one by one (respects PDB)
# (loop curl against http://localhost/api/accounts during the drain)
kubectl uncordon bank-prod-worker                        # maintenance done
```
(Postgres was on the **other** worker. Drain the Postgres node and you get scenario 19.)

## 3. Investigate
```bash
kubectl get nodes                      # bank-prod-worker  Ready,SchedulingDisabled
kubectl drain ... | tail               # "evicting pod ..." lines; "node/... drained"
kubectl -n bank get pods -o wide       # all pods moved to bank-prod-worker2
kubectl -n bank get pdb                # ALLOWED DISRUPTIONS shows what drain may evict
kubectl -n bank get events --sort-by=.lastTimestamp | grep -i evict
```
If a PDB blocks the drain you see: `Cannot evict pod as it would violate the pod's disruption budget` and the drain keeps retrying.

## 4. Why users saw nothing
Eviction honours the PDB (`minAvailable: 1`), replicas run on both nodes, the new pods get Ready before the next eviction proceeds, readiness removes terminating pods from endpoints, and the app does a graceful shutdown (`server.shutdown=graceful`, SIGTERM first). The ingress controller runs on the control-plane, so it is not affected.

## 5. Gotchas observed
- **Pods don't move back** after `uncordon`: all 7 pods stayed on one worker. Rebalance with a rollout (`kubectl rollout restart deploy/...`) or the descheduler; we got 3/4 spread after the restart.
- CoreDNS and metrics-server were drained too, so they must also have replicas/PDBs.
- The chart's `topologySpread` (with `nodeTaintsPolicy: Honor`) keeps the rebalance clean (scenario 02).

## 6. Prevention / checklist
1. PDB on every multi-replica service (but not so strict that nodes can never drain: `minAvailable` = all replicas blocks upgrades). 2. At least 2 replicas across nodes/zones, capacity for the surviving nodes. 3. Graceful shutdown + readiness + `terminationGracePeriodSeconds`. 4. One node at a time, verify, then the next. 5. StatefulSets/DBs: managed DB or a tested failover.

## 7. 30-second answer
"I cordon the node so nothing new lands there, then drain it; drain uses the eviction API, which respects PodDisruptionBudgets, so with minAvailable 1 and replicas on both nodes users saw no errors: 60 out of 60 requests succeeded. Afterwards uncordon, and rebalance the pods because Kubernetes doesn't move them back. The thing to watch is stateful pods with local volumes, which cannot move."

## 8. Commands to show
`kubectl cordon/drain/uncordon`, `kubectl get pdb`, `kubectl get pods -o wide`, `kubectl get events | grep -i evict`, a `curl` loop.

## 9. Follow-up questions
- **Cordon vs drain?** Cordon only blocks scheduling; drain also evicts.
- **PDB too strict?** Drain hangs (e.g. `minAvailable` = replicas, or `maxUnavailable: 0`); EKS upgrades fail after the timeout.
- **Eviction vs delete?** Eviction respects PDBs; `kubectl delete pod` does not.
- **DaemonSets?** Ignored with `--ignore-daemonsets`; emptyDir data is lost (`--delete-emptydir-data`).
- **EKS upgrade order?** Control plane first, then node groups with surge (maxUnavailable) and PDBs honoured.
