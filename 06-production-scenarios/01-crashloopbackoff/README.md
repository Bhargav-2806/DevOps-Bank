# Scenario 01: CrashLoopBackOff after a bad release (memory limit too low)

> **Tools.** Open source: `kubectl`, Prometheus + kube-state-metrics (alert `KubePodCrashLooping`). Banks: Dynatrace / AppDynamics / Splunk alerts with an on-call SLA. Interview line: "The tool tells me *that* it crashes; `describe` and `logs --previous` tell me *why*."
> **Local vs EKS.** Same on EKS. There you also check CloudWatch Container Insights (`pod_number_of_container_restarts`) and node memory pressure.

## 1. What users saw
Nothing. Prod has 2 healthy pods and `RollingUpdate` keeps them serving while the new pod crashes. `curl http://localhost/api/accounts` stayed `200` the whole time. On-call saw the alert: a new pod in `CrashLoopBackOff`, release stuck.

## 2. How to break it
A "cost saving" release lowers the API memory limit to 128Mi (JVM heap = 70% of it, too small to start Spring Boot):
```bash
cd 03-helm
helm upgrade devops-bank devops-bank -n bank -f devops-bank/values-prod.yaml \
  --set api.resources.limits.memory=128Mi --set api.resources.requests.memory=128Mi --timeout 20s
```
(With `--atomic --wait` Helm would roll back by itself after the timeout. Here we leave it broken to investigate.)

## 3. Investigate
```bash
kubectl -n bank get pods -l app=accounts-api
# accounts-api-585bd4477f-5zf6c   1/1  Running            0
# accounts-api-585bd4477f-ssqmq   1/1  Running            0
# accounts-api-69494466ff-7xq75   0/1  CrashLoopBackOff   3 (18s ago)   <- new ReplicaSet (different hash)

kubectl -n bank describe pod accounts-api-69494466ff-7xq75
#   State: Waiting  Reason: CrashLoopBackOff
#   Last State: Terminated  Reason: OOMKilled  Exit Code: 137   <- the real cause
#   Limits: memory: 128Mi
#   Events: ... Back-off restarting failed container

kubectl -n bank logs accounts-api-69494466ff-7xq75 --previous    # the PREVIOUS (dead) container
# log stops in the middle of startup, no stack trace: the kernel killed it (SIGKILL), the JVM never got to print anything

helm -n bank history devops-bank          # what changed, when
helm -n bank get values devops-bank       # shows limits.memory=128Mi
kubectl -n bank rollout status deploy/accounts-api
```
Reading the signals: **exit 137** = 128 + 9 (SIGKILL). `OOMKilled` = container went over its memory limit. Exit 1 with a stack trace would instead be an app error.

## 4. Root cause
The release set the memory limit to 128Mi. The JVM takes 70% for heap (about 90 MB) plus metaspace, threads and buffers, which together go over 128Mi during startup. The kernel OOM-killer kills the container, kubelet restarts it, and each restart waits longer (10s, 20s, 40s ... up to 5 min): that wait is `BackOff`, hence **CrashLoopBackOff**. The rolling update never got a Ready pod, so the old pods stayed (maxUnavailable 0).

## 5. Fix
```bash
helm -n bank rollback devops-bank 9 --wait        # 9 = last good revision from helm history
curl -s -o /dev/null -w "%{http_code}\n" http://localhost/api/accounts   # 200
```
Rollback creates a *new* revision (11) with the old manifest. Nothing was lost, and it is in `helm history` for audit.

## 6. Prevention
- Always deploy prod with `--atomic --wait --timeout`: a release that never gets Ready rolls back by itself.
- `maxUnavailable: 0` + readiness probes (already set) so a bad pod never takes traffic.
- Memory sizing from measurements (`kubectl top`, load test), reviewed in the PR; a CI policy check (e.g. Kyverno/conftest) that rejects limits under the known minimum.
- Alert on restarts, not only on outages. Run the same chart in a lower environment first (here QA exists only as `values-qa.yaml`, so the safety net in this lab is `--atomic`).

## 7. Interview: 30-second answer
"CrashLoopBackOff means the container keeps dying and kubelet waits longer between restarts. I start with `kubectl describe pod` for the last state and exit code, then `logs --previous` for the dead container. Exit 137 with OOMKilled means it exceeded its memory limit. In our case a release lowered the limit to 128Mi. Prod stayed up because a rolling update keeps the old pods until the new ones are Ready. I fixed it with `helm rollback` to the last good revision, and prevent it with `--atomic`, sizing from real usage and a policy check in CI."

## 8. Interview: commands to show
`kubectl get pods`, `kubectl describe pod`, `kubectl logs --previous`, `kubectl get events --sort-by=.lastTimestamp`, `helm history`, `helm get values`, `helm rollback`, `kubectl rollout status`.

## 9. Follow-up questions
- **Why `--previous`?** The current container is the new one that just started; the crash output is in the previous instance.
- **Exit codes?** 0 ok, 1 app error, 137 SIGKILL (OOMKilled or killed by something), 143 SIGTERM (normal stop), 139 segfault.
- **OOMKilled vs Java OutOfMemoryError?** OOMKilled is the kernel enforcing the cgroup limit (exit 137, no Java stack trace). A heap OOM is inside the JVM; with `ExitOnOutOfMemoryError` it exits with code 3 and logs the error.
- **Why didn't users notice?** RollingUpdate with maxUnavailable 0 + readiness: old pods keep serving until new ones are Ready.
- **How long is the back-off?** 10s doubling to a 5-minute cap; it resets after the container runs 10 minutes OK.
- **When is rollback wrong?** When the release also ran a DB migration. Helm does not undo data changes: use backward-compatible migrations.
- **Pod runs but is not Ready?** That's a readiness problem, not a crash loop (see the readiness scenario).
