# Extra 02: Kubernetes upgrade breaks an undocumented dependency, no rollback (Reddit "Pi-Day", March 2023)

> **Source (real incident).** Reddit Engineering post-mortem ([r/RedditEng](https://www.reddit.com/r/RedditEng/comments/11xx5o0)) and a readable summary: [Funky Penguin's write-up](https://geek-cookbook.funkypenguin.co.nz/blog/2023/03/24/post-mortem-reddit-pi-day-kube-1.25/). I could only open the summary, so facts below follow it.
> **Tools.** Open source: Calico, `pluto` / `kubent` (deprecated-API scanners), Velero. Banks: EKS with upgrade rehearsal in a **clone cluster**, add-ons managed as EKS add-ons, Terraform for every config. Interview line: "You cannot downgrade Kubernetes, so the only safe upgrade is the rehearsed one."
> **Local vs EKS.** EKS upgrades are covered in [../../07-eks/08-eks-upgrades.md](../../07-eks/08-eks-upgrades.md) and scenario 07 there (PDB, removed APIs). This one is the *other* failure: something you forgot you had.

## 1. What users saw
Reddit down for **more than 5 hours** after an upgrade of the Kubernetes version (1.23 to 1.24). Engineers joined the call within minutes, but fixing took hours.

## 2. How it happened
- Reddit's network (Calico **route reflectors**) picked nodes by the label `node-role.kubernetes.io/master`.
- Kubernetes moved to the label `...control-plane` and **removed the old `master` label in 1.24**.
- After the upgrade no node matched, route reflectors vanished, pod routing broke. That config was **not in git and not documented**.
- First symptom engineers saw was something else: API server timeouts calling admission webhooks.

## 3. Investigate (what you would run)
```bash
kubectl get nodes --show-labels | grep -i "master\|control-plane"
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations
kubectl get --raw /readyz?verbose
kubectl -n kube-system logs deploy/<cni-controller> --tail=50
kubectl get bgppeers,bgpconfigurations -A        # Calico: who is the route reflector?
```
Lesson in the order: the visible symptom (webhook timeouts) was **downstream** of the real cause (no pod network). Ask "what is the first thing that stopped working?"

## 4. Root cause
A removed label (documented in the release notes) that a **hidden, hand-made config** relied on. No staging rehearsal of that exact setup, and the backup/restore runbook was outdated (written for Docker, cluster used CRI-O), so rolling back was not possible.

## 5. Fix
Hours of manual debugging, removing the broken webhook configurations to unblock the API, and rebuilding the route-reflector selection. There is **no supported Kubernetes downgrade**; restore from etcd backup is the last resort and was untested.

## 6. Prevention
- Everything in git (CNI config, BGP, labels). If it is not in code, it will break at upgrade.
- Read the release notes for **removals**, run `kubent` / `pluto`, grep your own YAML for old labels and API versions.
- Rehearse upgrades on a clone of prod (same add-ons, same labels). On EKS: build a second cluster from Terraform and upgrade it first.
- Test the restore (etcd/Velero) **before** the day you need it.
- Upgrade control plane first, add-ons, then nodes; one minor version at a time.

## 7. Interview: 30-second answer
"Reddit's 2023 outage: they upgraded Kubernetes, which removed the `master` node label. Their Calico route reflectors were selected by that label in a config nobody had in git, so networking broke for over five hours, and rollback was impossible because Kubernetes can't be downgraded and the restore runbook was stale. So I keep every cluster config in code, scan for removals before upgrading, rehearse on a clone cluster, and test restores."

## 8. Interview: commands to show
```bash
kubent                                  # deprecated / removed APIs in the live cluster
pluto detect-files -d 03-helm/          # same, for chart files
kubectl get nodes --show-labels
aws eks describe-cluster --name bank-prod --query cluster.version
aws eks list-insights --cluster-name bank-prod   # EKS upgrade insights: warns about removals
```

## 9. Likely follow-ups
- **Why no rollback?** Upgrades migrate stored data in etcd; there is no reverse step. EKS also does not allow downgrading the control plane. Plan = rehearse + backup, not rollback.
- **What does a bank add?** A change record, a rehearsal evidence, a back-out plan that is "restore into a new cluster and cut DNS over", not "downgrade".
- **How do you find hidden dependencies?** Compare live objects with git (`kubectl get ... -o yaml` vs repo), and search for labels/selectors that match system labels.
