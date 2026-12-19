# Scenario 20: Pod evicted for disk usage (ephemeral storage) and node disk pressure

> **Tools.** Open source: kubelet eviction, node-problem-detector, Prometheus `node_filesystem_avail_bytes`, log rotation (logrotate/Fluent Bit), image GC. Banks: node disk sizing standards, log shipping to Splunk/CloudWatch (so logs don't fill disks), Dynatrace host alerts. Interview line: "Evicted is the kubelet protecting the node; a pod that writes to its own filesystem is the usual culprit."
> **Local vs EKS.** EKS nodes have an EBS root volume (default 20 GiB): images, container logs and emptyDir all share it. Fill it and the node goes `DiskPressure`, evicts pods and may go NotReady. Fix by bigger volume in the launch template, log rotation, image GC.

**Honest scope.** We reproduced the **pod-level** eviction for real. A **node-level** DiskPressure eviction is not safely reproducible here: KIND's kubelet runs with `evictionHard` thresholds at `0%` (we read it from the node's kubelet config), and filling your Mac's disk is not a risk worth taking. The node-level flow below is the standard behaviour, described, not executed.

## 1. What users saw
Pod level: only that one pod disappeared (a replicated service would not be noticed). Node level: several pods evicted at once and `NotReady` risk.

## 2. How to break it (pod level)
A pod with an ephemeral-storage limit that writes more than the limit (in a throw-away namespace, not prod):
```yaml
resources: { requests: { ephemeral-storage: 20Mi }, limits: { ephemeral-storage: 50Mi } }
command: ["sh","-c","dd if=/dev/zero of=/data/big bs=1M count=120; sleep 3600"]   # /data is an emptyDir
```

## 3. Investigate
```bash
kubectl -n scratch get pod disk-hog                       # STATUS Error/Evicted, Phase Failed
kubectl -n scratch get pod disk-hog -o jsonpath='{.status.reason}: {.status.message}'
#  Evicted: Pod ephemeral local storage usage exceeds the total limit of containers 50Mi.
kubectl -n scratch get events --sort-by=.lastTimestamp | grep -i evict
kubectl get pods -A --field-selector=status.phase=Failed      # all evicted pods (they stay until cleaned)
# node level:
kubectl describe node <n> | grep -E "DiskPressure|Conditions" -A6      # DiskPressure True, taint node.kubernetes.io/disk-pressure
kubectl get node <n> -o jsonpath='{.spec.taints}'
# on the node: df -h /var/lib/containerd /var/log ; du -sh /var/log/pods/* | sort -h | tail ; crictl images / crictl imagefsinfo
```

## 4. Root cause
Pod level: the container wrote 120 MB to an `emptyDir` while its limit was 50 MB; the kubelet's periodic check evicted it (`Evicted`). Node level: the node filesystem fell below the eviction threshold (default `nodefs.available<10%`, `imagefs.available<15%`), the node set `DiskPressure`, tainted itself, and the kubelet evicted pods by QoS and usage (BestEffort/Burstable above request first). Typical fillers: container logs, images, emptyDir, core dumps.

## 5. Fix
- Pod level: find who writes (`du` inside the pod), fix the app (log to stdout, clean temp files), size the limit correctly, and clean evicted pods: `kubectl delete pods --field-selector=status.phase=Failed -A`.
- Node level: free space (prune images, rotate/truncate logs, delete large emptyDirs), cordon the node, then replace it (EKS: new node group/instance); increase disk size for the future.

## 6. Prevention
- Set `ephemeral-storage` requests and limits on every container; ResourceQuota for it.
- Logs to stdout with rotation (`containerLogMaxSize`/`containerLogMaxFiles`) and shipping to a central system; never write data to the container filesystem.
- Node volume sizing, image GC thresholds, alerts at 70-80% disk; separate image filesystem if needed.
- PDB + replicas so evictions don't hurt; QoS: requests = limits for critical pods (evicted last).

## 7. 30-second answer
"Evicted pods mean the kubelet removed them to protect the node or enforce a limit. I read the pod's status message: we reproduced 'ephemeral local storage usage exceeds the limit of 50Mi'. At node level it's DiskPressure: the kubelet taints the node and evicts by QoS. I'd check df and the biggest consumers, which are usually container logs, images and emptyDir, then fix the writer, add limits and log rotation, and alert on disk well before the threshold."

## 8. Commands to show
`kubectl describe pod` (status message), `kubectl get events`, `kubectl get pods -A --field-selector=status.phase=Failed`, `kubectl describe node | grep -A6 Conditions`, `kubectl top nodes`, node `df -h`/`crictl`.

## 9. Follow-up questions
- **Evicted vs OOMKilled?** Evicted = kubelet policy (node pressure or ephemeral-storage limit) with the pod status `Evicted`; OOMKilled = the kernel killed one container over its memory limit (scenario 03).
- **Eviction order?** Pods exceeding requests first, then by priority and usage; BestEffort before Burstable before Guaranteed.
- **Do evicted pods restart?** The pod object stays `Failed`; a controller (Deployment) creates a replacement elsewhere.
- **Memory pressure?** Same mechanism (`memory.available<100Mi` hard threshold).
- **How does Karpenter/Auto Scaling help?** It replaces the bad node; it does not fix the writer.
