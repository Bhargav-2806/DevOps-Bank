# Scenario 04: Liveness vs readiness (restart vs "no traffic")

> **Tools.** Open source: Kubernetes probes, Prometheus `kube_pod_status_ready`, Blackbox exporter for synthetic checks. Banks: Dynatrace / AppDynamics synthetic monitoring plus the same Kubernetes probes. Interview line: "Readiness protects users, liveness protects the process. Mixing them up is how people cause outages."
> **Local vs EKS.** Same. On EKS the ALB/NLB target group also has its own health check (use IP targets + pod readiness gates so the load balancer and the probe agree).

## 1. What users saw
Nothing. Both tests ran on one of several pods in prod; 40 requests through the ingress all succeeded and were served only by the healthy pods.

## 2. How to break it
`/simulate/*` is not exposed on the Ingress, so port-forward to **one** pod:
```bash
P=<one accounts-api pod>
kubectl -n bank port-forward pod/$P 18081:8080 &
curl localhost:18081/simulate/readiness-fail      # A: readiness breaks
curl localhost:18081/simulate/readiness-recover   # undo A
curl localhost:18081/simulate/liveness-fail       # B: liveness breaks (the container restarts by itself)
```

## 3. Investigate
**A. Readiness fails** (observed):
```bash
kubectl -n bank get pods -l app=accounts-api       # that pod: 0/1 Running, restarts=0   <- NOT restarted
kubectl -n bank get endpointslice -l kubernetes.io/service-name=accounts-api \
  -o jsonpath='{range .items[*].endpoints[*]}{.targetRef.name} ready={.conditions.ready}{"\n"}{end}'
#   ... 9r58g ready=false          <- removed from the Service, the other 3 stay ready=true
for i in $(seq 40); do curl -s localhost/api/info | grep -o '"pod":"[^"]*"'; done | sort | uniq -c
#   only the 3 healthy pods answer
kubectl -n bank get events ... | tail            # Unhealthy: Readiness probe failed: HTTP probe failed with statuscode: 503
curl localhost:18081/actuator/health/readiness   # {"status":"OUT_OF_SERVICE", "readinessState":OUT_OF_SERVICE, "db":UP}
```
**B. Liveness fails** (observed):
```bash
kubectl -n bank get pod $P -w          # after ~30s: restarts=1
kubectl -n bank get events ...         # Unhealthy: Liveness probe failed 503 -> Killing: "failed liveness probe, will be restarted"
kubectl -n bank describe pod $P | grep -A4 "Last State"    # Terminated, Exit Code: 143 (SIGTERM, graceful stop)
kubectl -n bank logs $P --previous | tail                  # "Commencing graceful shutdown ... Graceful shutdown complete"
```

## 4. Root cause
Two different probes with two different jobs:
- **Readiness** = "can I take traffic *right now*?" Fail means the pod is removed from the Service endpoints. The container keeps running, **no restart**. Here the readiness group also checks the DB, so a DB outage makes every pod NotReady without restarting anything.
- **Liveness** = "is the process stuck beyond recovery?" After `failureThreshold` (3) failures at `periodSeconds` (10) = about 30 s, kubelet stops the container (SIGTERM, then SIGKILL after the grace period) and restarts it.

## 5. Fix
A: the pod recovers by itself when the cause goes away (`readiness-recover`); find why it refused traffic (dependency down, warming up, overloaded).
B: the restart is the fix for a deadlocked process; if it keeps happening, see CrashLoopBackOff (scenario 01) and find the real bug.

## 6. Prevention
- Readiness checks the dependencies the pod needs to serve; **liveness must NOT check the DB or other services** (a DB outage would restart every pod and make it worse).
- `startupProbe` for slow starts (already in the chart: up to 150 s) so liveness doesn't kill a JVM that is still booting.
- Sensible thresholds: not too aggressive (a GC pause must not trigger a restart), timeouts bigger than p99 latency.
- Minimum 2 replicas + PDB, so one pod leaving the Service never means an outage.
- Alert when ready pods < desired, not only on restarts.

## 7. Interview: 30-second answer
"Readiness decides whether a pod gets traffic: if it fails, the pod is removed from the Service endpoints but keeps running. Liveness decides whether the container gets restarted: after three failures kubelet restarts it. I tested both on prod: a failing readiness pod dropped out of the endpoints with zero restarts and users only hit healthy pods, and a failing liveness pod was restarted in about 30 seconds. The rule I follow: liveness is cheap and local, readiness checks dependencies, and slow starters get a startupProbe."

## 8. Interview: commands to show
`kubectl get pods`, `kubectl get endpointslice -l kubernetes.io/service-name=...` (or `kubectl get endpoints`), `kubectl describe pod` (probe config + Events), `kubectl get events --sort-by=.lastTimestamp`, `curl .../actuator/health/readiness`, `kubectl logs --previous`.

## 9. Follow-up questions
- **What if liveness checks the database?** A DB outage restarts all pods at once (restart storm), turning a partial outage into a full one. Keep liveness local.
- **What is a startupProbe for?** It holds off liveness/readiness until the app has started, so a slow JVM isn't killed in a loop (see `STARTUP_DELAY_SECONDS` in the app docs).
- **Pod is Running but 0/1?** Readiness failing (not a crash). `describe pod` -> Events.
- **Why exit 143?** SIGTERM (128 + 15), the graceful stop kubelet sends before it would SIGKILL (137) after `terminationGracePeriodSeconds`.
- **How do rolling updates use readiness?** A new pod must be Ready before an old one is removed; with a bad readiness check the rollout stalls (and `--atomic` rolls it back).
- **Readiness gates / ALB on EKS?** With the AWS Load Balancer Controller, pod readiness gates make the pod Ready only after the target is healthy in the load balancer, avoiding dropped requests during rollouts.
- **Can readiness flap?** Yes (overloaded pod): use `failureThreshold`/`successThreshold`, and fix capacity (HPA) rather than loosening the probe.
