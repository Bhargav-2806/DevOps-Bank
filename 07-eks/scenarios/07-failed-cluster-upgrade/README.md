# EKS Scenario 07: Cluster upgrade goes wrong (removed APIs, stuck drain, add-on mismatch)

> **NOT RUN: no AWS access. Outputs below are illustrative.**
> **Tools.** Open source: pluto, kubent, kubectl-convert, Velero. Banks: EKS upgrade insights + CAB-approved change window + rehearsal on non-prod + Terraform pipeline. Interview line: "Control plane upgrades don't roll back, so all the work is before the button."
> **Local vs EKS.** KIND: delete and recreate. EKS: live upgrade of the bank's cluster. See [../../08-eks-upgrades.md](../../08-eks-upgrades.md).

## 1. What users saw
During the Saturday window, a minor upgrade started. Control plane finished, but then: the node group upgrade stalled at 60%, some pods restarted, and an hour later the ingress controller crash-looped. Customer traffic saw brief 502s, then degraded capacity.

## 2. How to break it (AWS, conceptual)
- Deploy a workload that uses a removed API (an old `policy/v1beta1` PodDisruptionBudget or third-party controller that calls a removed API) and upgrade past the removal.
- Make a PDB block drain: `minAvailable: 2` with `replicas: 2` -> no pod may ever be evicted.
- Skip the add-on step: leave `vpc-cni`/`coredns`/LBC several versions behind.
```bash
kubectl -n bank patch pdb accounts-api --type=merge -p '{"spec":{"minAvailable":2}}'     # with 2 replicas
aws eks update-cluster-version --name bank-prod --kubernetes-version 1.34
aws eks update-nodegroup-version --cluster-name bank-prod --nodegroup-name system
```

## 3. Investigate (illustrative)
```bash
aws eks describe-update --name bank-prod --update-id <id>
# {"update": {"status": "Failed", "errors": [{"errorCode": "PodEvictionFailure", "errorMessage": "Reached max retries while trying to evict pods from nodes in node group system", "resourceIds": ["ip-10-20-3-41..."]}]}}
kubectl get nodes                                  # mixed versions: v1.33 and v1.34, some SchedulingDisabled
kubectl get pdb -A                                 # ALLOWED DISRUPTIONS = 0 ?
kubectl -n bank get pods -o wide                   # which pod can't be evicted?
kubectl -n nginx-ingress logs deploy/nginx-ic-nginx-ingress-controller | tail
# "failed to list *v1beta1.Ingress: the server could not find the requested resource"   -> removed API used by an old controller
kubectl -n kube-system get pods                    # coredns/aws-node CrashLoop or Pending?
aws eks list-insights --cluster-name bank-prod --filter kubernetesVersions=1.34            # what upgrade insights warned about
pluto detect-all-in-cluster -o wide                # deprecated/removed APIs in the cluster
kubectl get --raw /metrics | grep apiserver_requested_deprecated_apis                      # which deprecated APIs were still being called
```

## 4. Root cause (per variant)
- `PodEvictionFailure`: a PDB with zero allowed disruptions made the drain impossible.
- Ingress controller crash: an old controller version used an API removed in the new Kubernetes version.
- Pods failing after nodes upgrade: add-on versions (CNI/CoreDNS/kube-proxy) not upgraded with the control plane, or incompatible with the new version.

## 5. Fix
- PDB: set it to leave room (our chart uses `minAvailable: 1` with 2 replicas, which allows one eviction) and retry; as a break-glass for the node group, update with `--force` only after approval (it ignores PDBs).
- Controller: upgrade it (`helm upgrade nginx-ic ...` to a version supporting the new Kubernetes) and re-test the Ingress.
- Add-ons: `aws eks update-addon` to the compatible version (`describe-addon-versions`).
- Nodes: finish/restart `update-nodegroup-version`; Karpenter nodes: update AMI alias and let drift roll within disruption budgets.
- No rollback of the control plane: if truly broken, fail forward or cut over to a previous blue cluster (if blue/green).

## 6. Prevention
- Pre-flight: upgrade insights, `pluto`, add-on and controller compatibility matrix, PDB review (`ALLOWED DISRUPTIONS >= 1`), IP/capacity headroom.
- Rehearse on non-prod built from the same Terraform; same Helm releases; run the smoke tests.
- Stay within one minor at a time; upgrade 2 to 3 times a year so jumps are small.
- Window outside peak (never month-end), rollback plan written (blue/green or "restore from previous cluster"), communication plan.
- Post-upgrade smoke test: `curl /api/info`, HPA, PDB, Ingress, alerts.

## 7. Interview: 30-second answer
"A failed upgrade is almost always something I could have checked beforehand: removed APIs, PDBs that make drains impossible, or add-ons and controllers that don't support the new version. After the control plane upgrade I check `describe-update`, node versions and PDBs, upgrade add-ons, then nodes. The error `PodEvictionFailure` points at a PDB. There is no control-plane rollback, so I rehearse on non-prod and for risky jumps do blue/green clusters."

## 8. Interview: commands to show
`aws eks describe-update`, `aws eks list-insights`, `pluto detect-all-in-cluster`, `kubectl get nodes`, `kubectl get pdb -A`, `aws eks describe-addon-versions`.

## 9. Interview: likely follow-ups
- **Can you roll back?** No for control plane; yes for nodes/apps.
- **Order?** Control plane, add-ons, nodes (and verify controllers like LBC/Karpenter versions first).
- **How do you upgrade with zero downtime?** Multiple replicas, PDBs with room, readiness probes, topology spread, rolling node groups with `maxUnavailable`. Same as scenario 18.
- **What if the update gets stuck?** `describe-update` error code; check PDB, finalizers, IP exhaustion for surge nodes, instance capacity.
- **Extended support?** Gives time at a price; plan upgrades instead.
