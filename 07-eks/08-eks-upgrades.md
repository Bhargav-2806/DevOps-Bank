# 08. EKS upgrades without an outage

> **Status: theory + code. Nothing run on AWS. Outputs illustrative.**
> **Tools.** Open source: `pluto`, `kubent` (deprecated API scanners), `kubectl-convert`, Velero. Banks: change-managed upgrades in non-prod first with a CAB ticket, AWS **EKS upgrade insights**, Terraform pipeline; Kasten/AWS Backup for rollback data. Interview line: "Kubernetes upgrades are not rollback-able: you plan forward, test in lower environments, and keep the app tolerant."
> **Local vs EKS.** KIND: you recreate the cluster. EKS: you upgrade a live bank cluster. (This project has only `bank-prod`; a real bank would rehearse on a non-prod cluster built from the same Terraform.)

## Rules
1. **One minor version at a time** (1.32 -> 1.33 -> 1.34). Control plane **cannot be downgraded**.
2. **Control plane first, then add-ons, then nodes.** Kubelet may be up to **3 minor versions** older than the API server (for 1.28+), but keep the gap small.
3. EKS gives about **14 months** standard support per version, then **extended support** (about 12 more months, extra cost per cluster hour). Plan upgrades 2-3 times per year.
4. Upgrades take about 25-40 minutes for the control plane (API stays available; AWS replaces masters one by one, but clients can see brief errors: use retries).

## The checklist (what a senior says)
**Before**
- Read the Kubernetes and EKS release notes for removed APIs and changed defaults.
- `aws eks list-insights --cluster-name bank-prod` (upgrade insights: deprecated API usage in the last 30 days).
- Scan manifests and Helm releases: `pluto detect-helm -o wide`, `kubent`. Our chart uses stable APIs (`apps/v1`, `networking.k8s.io/v1`, `autoscaling/v2`, `policy/v1`), so it is safe.
- Check add-on compatibility: `aws eks describe-addon-versions --kubernetes-version 1.34 --addon-name vpc-cni`; also third-party: LBC, Karpenter, NGINX IC, metrics-server.
- **PDBs** must allow nodes to drain (a PDB with `minAvailable` = replicas blocks the drain forever; see scenario 18). Enough free IPs (surge nodes need IPs) and capacity.
- Backups (RDS snapshot, etcd is AWS's), freeze deployments, announce window, rollback = "fix forward or rebuild", have both documented.

**During** (Terraform: change `cluster_version`, plan, apply)
```bash
# ILLUSTRATIVE
aws eks update-cluster-version --name bank-prod --kubernetes-version 1.34
aws eks describe-update --name bank-prod --update-id <id>          # Status: InProgress -> Successful
aws eks update-addon --cluster-name bank-prod --addon-name vpc-cni --addon-version v1.20.x-eksbuild.1
aws eks update-nodegroup-version --cluster-name bank-prod --nodegroup-name system   # rolling: new node, cordon, drain old
# Karpenter nodes: update EC2NodeClass AMI alias -> drift replaces nodes within disruption budgets
kubectl get nodes -L eks.amazonaws.com/nodegroup ; kubectl get pods -A | grep -v Running
```
Managed node group update: AWS launches new nodes with the new AMI, cordons and drains old ones, respecting PDBs (up to 15 minutes per node, then fails unless `force`). Tune `updateConfig.maxUnavailable` (or percentage).

**After**
- Smoke test through the Ingress (`curl /api/info`), check HPA, PDB, Ingress, CoreDNS, metrics, alert dashboards.
- Run `helm list -A`, check for pods in non-Running states, review new deprecation warnings in the audit log.

## Alternative: blue/green cluster
Build a new cluster at the new version from the same Terraform, deploy the same Helm release, shift traffic with Route 53 weighted records. Safest rollback, costs double briefly; extra work for stateful parts (here DB is RDS so it is shared). Large banks use it for risky jumps.

## How to explain in an interview
**30-second answer.** "I upgrade one minor at a time: first scan for removed APIs with EKS upgrade insights and pluto, check add-on and controller compatibility and PDBs, rehearse on a lower environment, then upgrade the control plane, add-ons, and finally nodes through a rolling replacement that respects PDBs. There is no rollback for the control plane, so the real safety is testing, backups and a readiness-probe-and-PDB-protected app. After the upgrade I smoke test via the ingress."

**Commands to show.** `aws eks describe-cluster --query cluster.version`, `aws eks list-insights`, `pluto detect-all-in-cluster`, `kubectl get nodes` (versions), `kubectl get pdb -A`, `helm list -A`.

**Likely follow-ups**
- *Can you roll back?* Control plane: no. Nodes: yes (previous AMI/launch template). Apps: Helm rollback. So test first or use blue/green.
- *A drain hangs during node upgrade?* Overly strict PDB, pod with a finalizer/local storage, or `terminationGracePeriod` too long. Scenario 07.
- *Version skew?* kubelet <= API server, up to 3 minors for 1.28+. kubectl +-1.
- *What breaks most often?* Removed APIs, add-on incompatibility (CNI, CoreDNS), PDB drains, IP/capacity shortage during surge, AMI changes (e.g. kernel, containerd config).
- *Extended support?* Costly and only a stopgap: it gives time but is not a plan.
