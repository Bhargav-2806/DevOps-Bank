# Scenario 03: OOMKilled at runtime (native memory leak)

> **Tools.** Open source: Prometheus (`container_memory_working_set_bytes` vs limit, `kube_pod_container_status_last_terminated_reason{reason="OOMKilled"}`), Grafana, `kubectl top`. Banks: Dynatrace / AppDynamics memory profiling and heap/native-memory dashboards with alerting. Interview line: "Restarts hide a leak; the dashboard trend shows it."
> **Local vs EKS.** Same behaviour (cgroup limit). On EKS see CloudWatch Container Insights `pod_memory_utilization_over_pod_limit`; node-level OOM shows in the node's `dmesg`/kubelet logs; with Karpenter/CA, memory *requests* drive node sizing.

## 1. What users saw
Almost nothing: 20 of 20 test requests returned `200` while a pod was killed and restarted (2 replicas + readiness). Real users on that one pod could get a failed/reset request during the kill. On-call saw restart count go up and a brief `NotReady`.

## 2. How to break it
Leak off-heap memory on **one** prod pod (the `/simulate/*` endpoints are NOT exposed on the Ingress, so use port-forward to a single pod):
```bash
P=$(kubectl -n bank get pods -l app=accounts-api -o name | head -1)
kubectl -n bank port-forward $P 18080:8080 &
for i in 1 2 3 4 5 6; do curl -s "localhost:18080/simulate/memory-leak?mb=50"; echo; sleep 2; done
```
The pod survived 150 MB and died on the 4th step (about 200 MB leaked; baseline use was about 230Mi, limit 384Mi).

## 3. Investigate
```bash
kubectl -n bank get pods -l app=accounts-api            # RESTARTS 1 (28s ago); status briefly OOMKilled / NotReady
kubectl -n bank describe pod <pod> | grep -A5 "Last State"
#   Last State: Terminated  Reason: OOMKilled  Exit Code: 137
#   Limits: memory 384Mi
kubectl -n bank get events --field-selector involvedObject.name=<pod> --sort-by=.lastTimestamp
#   Unhealthy: Liveness/Readiness probe failed ... connection refused   <- the process was already dead
kubectl top pod -n bank                                  # memory climbing toward the limit (metrics lag ~30-60s)
docker exec bank-prod-worker dmesg | grep -i "memory cgroup"   # on EKS: node dmesg / SSM session
#   Memory cgroup out of memory: Killed process (java) anon-rss:390312kB    <- ~381Mi, at the 384Mi limit
curl localhost/api/info        # leakedMb is 0 again: a restart "fixes" the symptom, not the leak
```
Note the order of evidence: the probe failures are a *consequence*, the kernel OOM message is the cause.

## 4. Root cause
Off-heap (direct/native) memory grew until the container's total memory (heap + metaspace + threads + native buffers) hit the cgroup limit (384Mi). The kernel OOM-killer sent SIGKILL (exit 137). The JVM heap was never the problem (`heapMaxMb: 261`, GC could not help): this is why a heap-only dashboard looks fine. Java never printed an `OutOfMemoryError`: the process was killed from outside.

## 5. Fix
Short term: the restart already recovered the pod; if it keeps happening, roll back the release that introduced the leak (`helm rollback`). Real fix: find the leak (native memory tracking `-XX:NativeMemoryTracking=summary` + `jcmd VM.native_memory`, heap dump, profiler), then ship a patched image through the normal Helm release.
Do not "fix" it by only raising the limit: it delays the OOM and costs money (on EKS: larger nodes).

## 6. Prevention
- Alerts: memory working set > 85% of limit for 10 min; any `OOMKilled` termination; restart rate.
- Cap off-heap in the JVM so it fails *inside* Java with a stack trace instead of an anonymous kill: `-XX:MaxDirectMemorySize=64m` (an `OutOfMemoryError: Direct buffer memory`, exit 3 with `ExitOnOutOfMemoryError`, is far easier to debug than exit 137).
- Size limits from load-test data: JVM heap (70%) + ~25% for non-heap headroom. Set requests = typical use, limit = peak.
- 2+ replicas, PDB, readiness probe so one pod dying doesn't hurt users; `terminationGracePeriodSeconds` + graceful shutdown (already configured).
- QoS: requests below limits = Burstable. If requests == limits (Guaranteed) the pod is evicted last under *node* pressure.

## 7. Interview: 30-second answer
"OOMKilled means the container went over its memory limit and the kernel killed it, exit code 137. I confirm with `describe pod` (Last State), and the node's `dmesg` shows the cgroup OOM line. The heap graph can look fine because the leak is off-heap. Two replicas and readiness kept users on 200 while it restarted. I'd find the leak with native memory tracking, cap direct memory in the JVM so the failure is a Java error with a stack trace, and alert on memory against the limit rather than only on restarts."

## 8. Interview: commands to show
`kubectl describe pod | grep -A5 "Last State"`, `kubectl get events --sort-by=.lastTimestamp`, `kubectl top pod`, `kubectl get pod -o jsonpath='{.status.containerStatuses[0].lastState}'`, node `dmesg | grep -i "memory cgroup"`, `helm history/rollback`.

## 9. Follow-up questions
- **OOMKilled vs Evicted?** OOMKilled = container exceeded *its own* limit (cgroup). Evicted = the kubelet removed pods because the *node* ran low (memory/disk pressure), lowest QoS first. Different fix.
- **Request vs limit?** Request is for scheduling and the HPA percentage; the limit is the hard ceiling for the kill. CPU over the limit is throttled; memory over the limit is killed.
- **Why exit 137?** 128 + 9 (SIGKILL). 143 = SIGTERM (normal stop). Exit 3 here = JVM heap OOM with `ExitOnOutOfMemoryError`.
- **Why did the JVM not see it?** The kernel kills the process; the JVM only knows its heap. Container-aware flags (`MaxRAMPercentage`) size the heap, not native memory.
- **Side effect we saw:** after the restart the JVM start-up burst pushed CPU to about 190% of the request, so the **HPA scaled the API from 2 to 4 pods** (it scales back down after the 5-minute stabilization). A restart storm can therefore trigger scale-out and cost.
- **Is a bigger limit a fix?** No, it delays the failure; it's right only if measurement shows a real higher working set.
- **How do you find which pod/container?** `kubectl get pods -A -o json | jq` on `lastState.terminated.reason`, or the Prometheus `kube_pod_container_status_last_terminated_reason` alert.
