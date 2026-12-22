# Extra 01: Automatic OS update wipes the CNI routes on every node (Datadog, March 2023)

> **Source (real incident).** Datadog's own post-mortems: [infrastructure connectivity issue](https://datadoghq.com/blog/2023-03-08-multiregion-infrastructure-connectivity-issue) and [platform-level impact](https://datadoghq.com/blog/engineering/2023-03-08-deep-dive-into-platform-level-impact). Facts below are from those pages.
> **Tools.** Open source: Cilium, Calico, Flatcar/Bottlerocket (immutable OS), Kured (controlled reboots). Banks: EKS managed node groups with a **pinned AMI**, Bottlerocket or Amazon Linux AMI rolled by a pipeline, never `unattended-upgrades` on nodes. Interview line: "Nodes are cattle: I replace them with a new image through a pipeline, I never let the OS patch itself in place."
> **Local vs EKS.** KIND nodes are containers, so you cannot repeat this. On EKS the same class of bug exists with the VPC CNI plus any node agent that touches routes or iptables.

## 1. What users saw
Datadog (a monitoring product many banks use) went down in 5 regions at the same minute. Roughly **27 hours** of degraded service, about **48 hours** until all historical data was backfilled. A bank would feel this as: no metrics, no alerts, blind during an incident.

## 2. How it happened (cannot be broken on KIND)
- 06:00 UTC on 8 March 2023: an automatic security update of `systemd` ran on Ubuntu 22.04 nodes.
- `systemd-networkd` restarted and **deleted the routes the Cilium CNI had installed**. Pods on the node lost the network.
- Why 5 regions at once: the base image had a legacy update channel enabled, and every node had the same default update window (06:00 to 07:00 UTC).
- Why nobody saw it in testing: freshly booted nodes were fine (networkd starts *before* the CNI adds routes). Only **long-running** nodes broke.

## 3. Investigate (what you would run)
```bash
kubectl get nodes                                # many NotReady at the same time = a common cause, not bad luck
kubectl describe node <n> | sed -n '/Conditions/,/Addresses/p'
# on the node (SSM Session Manager, no SSH):
ip route                                         # pod CIDR routes missing
journalctl -u systemd-networkd --since "06:00"   # restart at the same minute
grep -i "unattended\|systemd" /var/log/apt/history.log
```
Pattern to say out loud: **"everything broke at the same minute across unrelated regions, so look for a shared schedule, not a shared network."**

## 4. Root cause
An in-place OS package update on a running node changed network state that the CNI had written. The update channel was enabled by the base image, not by anyone's decision, so no change ticket existed.

## 5. Fix (what Datadog did)
Disabled the legacy update channel in all regions, set `systemd-networkd` to leave the routing table alone on restart, rebooted or replaced nodes. Careful part: where nodes were **replaced**, local data was lost and mass replacement hit cloud API **rate limits**. Control planes were restored before clusters; live data before historical data.

## 6. Prevention (bank view)
- Immutable, pinned node image (AMI id in the launch template); patch by **replacing** nodes through a pipeline, with change approval.
- Never one schedule for everyone: roll one region or AZ, wait, then the next (canary nodes).
- Disable OS auto-update agents on nodes; use `maxUnavailable` and PDBs during replacement.
- Region independence: no shared config that fires in all regions at once.
- Alert on "more than X% nodes NotReady".

## 7. Interview: 30-second answer
"A real example is Datadog in March 2023. An automatic systemd update ran at the same time on nodes in five regions, restarted networkd and deleted the CNI routes, so pods lost networking. The lesson is that in-place OS patching on nodes is a hidden change with a shared schedule. On EKS I pin the AMI, replace nodes by pipeline with canaries per AZ, and alert when many nodes go NotReady together."

## 8. Interview: commands to show
```bash
kubectl get nodes -o wide
kubectl get nodes --sort-by=.metadata.creationTimestamp      # old nodes broke, new ones did not
aws eks describe-nodegroup --cluster-name bank-prod --nodegroup-name ng1 --query 'nodegroup.{ami:releaseVersion,type:amiType,update:updateConfig}'
aws eks update-nodegroup-version --cluster-name bank-prod --nodegroup-name ng1   # controlled rolling replacement
```

## 9. Likely follow-ups
- **Why did new nodes work?** Boot order: networkd started before the CNI wrote routes, so nothing to delete. Only an update *after* the CNI ran hurt. Lesson: test the *upgrade path on a long-running node*, not just a fresh one.
- **Would managed node groups have saved you?** Not by themselves; the saver is a pinned AMI plus staged rollout.
- **How to recover 1000s of nodes?** Rate limits matter: replace in batches, restore control plane first, prioritise live traffic over backfill.
