# Scenario 23: HPA in production: seven things interviewers ask about

> **Status.** Written for you to run yourself on `bank-prod`. Nothing here was executed when it was written, so the "expected" outputs come from how HPA and metrics-server normally behave. Replace them with what you actually see. Scenario [14](../14-hpa-scaling) is the one that **was** run (scale-up 2 to 4 pods in 30 s, and the no-request HPA); this file extends it with the follow-up questions interviewers ask.
>
> **Tools.** Open source: HPA (`autoscaling/v2`), metrics-server, Prometheus Adapter, KEDA (queues, cron, Prometheus), VPA (request sizing), Karpenter / Cluster Autoscaler (nodes), PgBouncer. Banks: HPA + KEDA, capacity-planned minimums before peaks (salary day, month end, festival sales), load tests, RDS Proxy / PgBouncer in front of the database. Interview line: "HPA is a feedback loop on a lagging metric. Know the lag, the limits and what sits behind it."
> **Local (KIND) vs EKS.** Same HPA objects. On EKS new pods that do not fit go `Pending` and Karpenter adds a node (add about a minute or more to the lag). The database is RDS, with its own `max_connections` set by instance size, so the connection-budget problem (F) is the same, just with RDS Proxy as the fix.

## The formula and the defaults (memorise)
`desiredReplicas = ceil( currentReplicas x currentMetric / targetMetric )`. HPA ignores changes within a **10% tolerance**. It syncs every **15 s**.
- Utilization = usage / **request**, averaged over pods. No request, no percentage.
- Scale-up: no stabilization, up to +100% or +4 pods per 15 s (whichever is larger).
- Scale-down: **300 s stabilization window** (uses the highest recommendation in the window), then up to -100% per 15 s.
- Pods still starting or not Ready are treated conservatively; CPU of a pod in its first minutes is not trusted (`--horizontal-pod-autoscaler-cpu-initialization-period`, default 5 min).
- Chart values here (`values-prod.yaml`): min 2, max 4, CPU target 70%, API request `100m` CPU, DB-pool of 5 per pod.

## Symptom to cause (cheat sheet)
| What you see | Likely cause | First command |
|---|---|---|
| `TARGETS cpu: <unknown>/70%` | metrics-server down or unreachable, pod not Ready, or **no CPU request** | `kubectl describe hpa`, `kubectl top pods`, `kubectl get apiservice v1beta1.metrics.k8s.io` |
| `FailedGetResourceMetric ... missing request for cpu` | container has no `resources.requests.cpu` (check **every** container, including sidecars) | `kubectl get deploy -o jsonpath='{..resources}'` |
| Replicas stuck at max, CPU still high | `ScalingLimited True TooManyReplicas`: `maxReplicas` too low, or the app is bottlenecked elsewhere | `kubectl describe hpa` -> Conditions |
| Replicas bounce up and down every few minutes | metric oscillates + short/zero scale-down window, or target too close to normal load | `kubectl get hpa -w`, `describe` events |
| Users slow for 1 to 3 minutes during a spike | scaling lag: metrics delay + start time + (node provisioning) | timeline in section E |
| Scale-up makes things worse, new pods NotReady/crash | **DB connections** exhausted (pods x pool > `max_connections`) | `kubectl logs`, `SHOW max_connections` |
| HPA scales but pods are `Pending` | no node capacity | `kubectl describe pod`, scenario 06, Karpenter |
| Never scales down | memory metric on a JVM (heap never shrinks), 300 s window, a spike pattern, or `minReplicas` | `describe hpa`, which metric |
| Two HPAs on one Deployment / HPA vs `replicas:` in Git | `AmbiguousSelector`, or Helm resets replicas on every deploy | `kubectl get hpa -A`; chart already omits `replicas` when HPA is on |

## 1. What users saw
Depends on the sub-scenario: latency climbs during a spike and does not recover (A, D), recovers late (E), or **gets worse** after "more pods" arrive (F). In all of them the Deployment looks healthy and no pod is crashing, at least at first.

## 2. How to break it (hands-on)
Prep: `kubectl config use-context kind-bank-prod`; confirm prod is healthy (`curl http://localhost/api/accounts`) and `kubectl -n bank get hpa` shows `cpu: x%/70%` for both `netbanking-ui` and `accounts-api`. Use two terminals: one for the commands, one running `kubectl -n bank get hpa -w`.

### A. metrics-server missing or broken (safe, 3 minutes)
```bash
kubectl -n kube-system get deploy metrics-server          # installed by 04-ingress/install.sh
kubectl -n kube-system scale deploy metrics-server --replicas=0
sleep 90
kubectl top pods -n bank                                  # expected: error: Metrics API not available
kubectl -n bank get hpa                                   # expected: cpu: <unknown>/70%
kubectl -n bank describe hpa accounts-api | tail -15      # expected: ScalingActive False, FailedGetResourceMetric ... unable to fetch metrics
kubectl get apiservice v1beta1.metrics.k8s.io             # expected: AVAILABLE False (MissingEndpoints)
```
Now spike CPU (see the helper in E) and watch: **replicas do not change.** HPA fails safe: no data, no decision. Same silent failure happens if metrics-server crashes under a node-certificate problem (`x509: cannot validate certificate`, why `--kubelet-insecure-tls` is set on KIND but removed on EKS) or if its APIService is blocked by a NetworkPolicy.
```bash
# restore
kubectl -n kube-system scale deploy metrics-server --replicas=1
kubectl -n bank get hpa     # numbers return within ~1 minute
```

### B. No (or wrong) CPU requests
The no-request case is already in [scenario 14](../14-hpa-scaling) (`<unknown>`, `missing request for cpu`). Two sibling mistakes worth knowing:
- **Request far too small** (e.g. `1m`): any activity is thousands of percent, HPA jumps to max immediately.
- **Request far too big** (e.g. `2` cores for a small app): usage never reaches the target, HPA never scales, you pay for idle capacity.
- **Sidecar without a request** in the same pod: with the `Resource` metric type the pod's usage is summed over all containers, so every container needs a request. (The `ContainerResource` type can target one container.)
```bash
kubectl create ns scratch 2>/dev/null
kubectl -n scratch create deployment noreq --image=postgres:16-alpine -- sleep 3600
kubectl -n scratch autoscale deployment noreq --cpu 50% --min=1 --max=3
kubectl -n scratch describe hpa noreq | tail -8
kubectl -n scratch set resources deployment noreq --requests=cpu=100m          # fix; <unknown> goes away after a minute
```

### C + D. Flapping and "stuck at maxReplicas" (synthetic load, scratch namespace)
A pod that burns CPU for 90 s, rests 90 s, on the **wall clock** so all replicas pulse together. This is a stand-in for bursty traffic (batch, market open, payment files). Each pod is capped at `200m` against a `100m` request, so usage can reach 200% of request.
```bash
kubectl create ns scratch 2>/dev/null
kubectl apply -f - <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata: { name: pulse, namespace: scratch }
spec:
  replicas: 1
  selector: { matchLabels: { app: pulse } }
  template:
    metadata: { labels: { app: pulse } }
    spec:
      containers:
        - name: burn
          image: postgres:16-alpine
          command: ["sh", "-c"]
          args:
            - |
              while true; do
                if [ $(( $(date +%s) / 90 % 2 )) -eq 0 ]; then
                  i=0; while [ $i -lt 200000 ]; do i=$((i+1)); done
                else
                  sleep 1
                fi
              done
          resources: { requests: { cpu: 100m }, limits: { cpu: 200m } }
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: { name: pulse, namespace: scratch }
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: pulse }
  minReplicas: 1
  maxReplicas: 4
  metrics:
    - type: Resource
      resource: { name: cpu, target: { type: Utilization, averageUtilization: 50 } }
  behavior:
    scaleDown: { stabilizationWindowSeconds: 0 }      # the bad config: react instantly in both directions
EOF
kubectl -n scratch get hpa pulse -w | while read l; do echo "$(date +%T) $l"; done
```
**Expected (D):** in a burning phase usage is about 200% of request, `desired = ceil(1 x 200/50) = 4` = max. `describe hpa` shows `ScalingLimited True TooManyReplicas: the desired replica count is more than the maximum replica count`. If real demand needs 6, you are now capped at 4 and latency stays bad. That condition is the thing to alert on.
**Expected (C):** in the resting phase usage drops to about 0%, and with a 0 s window the HPA goes 4 -> 1 within a minute, then back to 4 in the next burn: **flapping**. Each cycle starts and kills pods (cold starts, lost connections, cache and JIT warm-up).
**Fix, then compare:**
```bash
kubectl -n scratch patch hpa pulse --type=merge -p '{"spec":{"behavior":{"scaleDown":{"stabilizationWindowSeconds":300,"policies":[{"type":"Pods","value":1,"periodSeconds":60}]}}}}'
```
Over the next two cycles replicas should stay at 4 through the resting phase and then step down one pod per minute. Other levers: raise the target, raise `minReplicas` for known peaks, add a **longer scale-up policy** only if scale-up is too aggressive, and smooth the metric (average over a longer window with Prometheus Adapter/KEDA).
```bash
kubectl delete ns scratch      # cleanup (also removes the scenario-14 scratch objects)
```

### E. Scaling lag: measure it on the real API
```bash
# helper: port-forward to each API pod (the /simulate/* endpoints are not on the Ingress)
PF=(); i=0
for P in $(kubectl -n bank get pods -l app=accounts-api -o name); do i=$((i+1)); kubectl -n bank port-forward $P 1830$i:8080 >/dev/null 2>&1 & PF+=($!); done
sleep 3
# in a second terminal, timestamp every pod change:
#   kubectl -n bank get pods -l app=accounts-api -w | while read l; do echo "$(date +%T) $l"; done
date +%T; for p in 18301 18302; do curl -s "localhost:$p/simulate/cpu-spike?seconds=150&threads=2"; echo; done
```
Write down four timestamps: spike start (t0), HPA first shows high CPU, `SuccessfulRescale` event, new pod `1/1 Ready`.
```bash
kubectl -n bank describe hpa accounts-api | grep -E "SuccessfulRescale|New size"
kubectl -n bank get events --sort-by=.lastTimestamp | tail -15
kill "${PF[@]}"        # stop the port-forwards (zsh: PF is 1-indexed and works the same)
```
**Expected** (from scenario 14: about 30 s to decide, about 30 s for the JVM to become Ready), so roughly **a minute** from t0 until extra capacity serves traffic. Breakdown to quote:
| Step | Typical time |
|---|---|
| Pods' CPU reaches metrics-server (scrape interval + window) | 15 to 60 s |
| HPA sync loop picks it up | up to 15 s |
| Scheduler places the pod (if a node has room) | 1 to 2 s |
| Image pull (cached on node / not cached) | 0 s / 10 to 60 s |
| App start (JVM) + readiness probe period | about 30 s here (`startupDelaySeconds` can make it 60+) |
| **If the node is full:** Karpenter / CA adds a node | 1 to 3 min extra |

**Reducing lag:** keep a higher `minReplicas` before known peaks, lower the target (50 to 60%) to leave headroom, faster start (CDS/AOT/native image, smaller image, warmed image on node), pause-pod "overprovisioning" or Karpenter headroom so a node already exists, scale on a **leading** signal (requests per second, queue depth, KEDA cron before payroll day) instead of CPU, and make sure readiness only waits for what matters. Optional: `./03-helm/deploy-prod.sh --set api.startupDelaySeconds=60` makes the lag visibly worse; re-run `deploy-prod.sh` to restore.

### F. DB connection exhaustion when the HPA scales out
Each API pod opens a Hikari pool of **5** (`spring.datasource.hikari.maximum-pool-size=5`) and fills it at start. With max 4 pods that is 20 connections, far below Postgres' default 100, so on KIND nothing breaks. To feel the real-world failure, shrink the DB's limit for the lab (this restarts Postgres once, like scenario 10, about 30 s of 502s on `/api`; data is kept on the PVC).
```bash
PSQL='psql -U $POSTGRES_USER -d $POSTGRES_DB'
kubectl -n bank exec postgres-0 -- sh -c "$PSQL -c 'SHOW max_connections;' -c 'SELECT count(*) FROM pg_stat_activity WHERE datname = current_database();'"
#  expected: 100, and 10 (2 pods x 5) plus your own session
kubectl -n bank exec postgres-0 -- sh -c "$PSQL -c 'ALTER SYSTEM SET max_connections = 12;'"
kubectl -n bank delete pod postgres-0 && kubectl -n bank wait --for=condition=Ready pod/postgres-0 --timeout=120s
kubectl -n bank get pods -l app=accounts-api               # wait until both API pods are 1/1 again
```
Now trigger the scale-out (the helper and spike from E, 150 s). Expected: HPA wants 4 pods, but the new pods **cannot get their 5 connections** (2 existing pods already hold 10 of the 12).
```bash
kubectl -n bank get pods -l app=accounts-api               # extra pods 0/1 or CrashLoopBackOff
kubectl -n bank logs <new-pod> | grep -iE "too many clients|FATAL|HikariPool"
#  expected: FATAL: sorry, too many clients already
kubectl -n bank get hpa accounts-api                       # HPA still asking for more: it only sees CPU
```
Existing pods keep serving. Scale-out gave **no extra capacity**, and every restart or reconnect storm makes it worse. The same happens in production when pods x pool exceeds RDS `max_connections` (which scales with instance memory), or when another service shares the same database.
```bash
# restore
kubectl -n bank exec postgres-0 -- sh -c "$PSQL -c 'ALTER SYSTEM RESET max_connections;'"
kubectl -n bank delete pod postgres-0 && kubectl -n bank wait --for=condition=Ready pod/postgres-0 --timeout=120s
kubectl -n bank get pods; curl -i http://localhost/api/accounts
```
**Connection budget rule:** `maxReplicas x poolSize x (number of services using the DB) + admin/migration/monitoring headroom < max_connections`, and the DB must also have the CPU/IO to serve them. Fixes: **PgBouncer / RDS Proxy** (many app connections share few DB connections), a smaller pool (`maximum-pool-size` is not "more is better"; DB throughput often drops when you add connections), a sane `maxReplicas`, per-service DB users with limits, and alerts on `pg_stat_activity` count against `max_connections`.

### G. "I delete a pod by hand. What brings it back, and where does the HPA come in?"
**Short answer:** the **ReplicaSet** brings it back. The HPA does not create or delete pods. It only changes `spec.replicas` on the Deployment, based on metrics. Deleting a pod does not change that number, so the ReplicaSet simply notices "I have 1, I want 2" and creates a replacement.
```
 HPA  --(sets spec.replicas, every 15 s, from metrics)-->  Deployment
 Deployment  --(owns, rolling updates)-->  ReplicaSet  --(keeps N pods alive)-->  Pods
 you: kubectl delete pod  ->  ReplicaSet sees actual < desired  ->  creates a new pod (new name, new IP)
                                                                     -> scheduler -> kubelet -> startup -> readiness -> in the Service endpoints
```
```bash
kubectl -n bank get deploy,rs,pods -l app=accounts-api                    # note the ReplicaSet name and pod names
# terminal 2:  kubectl -n bank get pods -l app=accounts-api -w
# terminal 3 (traffic):  for i in $(seq 1 90); do curl -s -o /dev/null -w "%{http_code} " http://localhost/api/info; sleep 1; done
kubectl -n bank delete pod <one-accounts-api-pod>
kubectl -n bank describe rs <replicaset-name> | tail -8                   # expected: SuccessfulCreate: Created pod ...
kubectl -n bank get hpa accounts-api                                      # REPLICAS unchanged (2); no SuccessfulRescale event
```
Expected: the old pod goes `Terminating` (SIGTERM, up to 30 s grace, the API drains in-flight requests), a new pod with a new name appears within about a second, and takes about 30 s to become `1/1` while the other pod serves. Traffic should stay 200 because one pod remains. Now delete **both** pods at once and watch terminal 3: expect a short run of 502/503 until the first replacement is Ready. A PodDisruptionBudget does **not** stop this: PDBs only apply to *evictions* (drain, autoscaler), not to `kubectl delete pod`.

**Where the HPA does act:**
```bash
kubectl -n bank scale deploy accounts-api --replicas=1       # you override the replica count by hand
kubectl -n bank get hpa accounts-api -w                      # within ~15-30 s the HPA sets it back to minReplicas (2)
```
And if you delete a pod *during load*: the surviving pod now carries double the traffic, CPU per pod rises, and the HPA may legitimately raise the replica count. That is a reaction to the metric, not to the deletion. A pod being `Terminating` or not Ready is excluded from the average, which is why metrics can look odd for a minute.

Related, often confused:
- **Container crash** (OOM, exit 1): the *kubelet* restarts the container inside the same pod (`RESTARTS` grows, `CrashLoopBackOff` backoff). The ReplicaSet is not involved.
- **Pod deleted / node lost / evicted**: the *ReplicaSet* creates a new pod, possibly on another node.
- **StatefulSet (our Postgres)**: the controller recreates `postgres-0` with the **same name** and re-attaches the same PVC (scenario 19), so it is not interchangeable like Deployment pods.
- **Bare Pod (no controller)**: deleted means gone for good. That is why prod never runs bare pods.
- **Deleting the Deployment** deletes the ReplicaSet and pods (cascade); deleting the HPA leaves the replica count where it is; nothing scales afterwards.

## 3. Investigate (generic loop)
```bash
kubectl -n bank get hpa; kubectl -n bank describe hpa accounts-api        # TARGETS, Conditions (AbleToScale, ScalingActive, ScalingLimited), Events
kubectl top pods -n bank; kubectl top nodes                                # metrics API alive?
kubectl get apiservice v1beta1.metrics.k8s.io
kubectl -n bank get deploy accounts-api -o jsonpath='{.spec.template.spec.containers[*].resources}'; echo
kubectl -n bank get pods -l app=accounts-api -o wide                       # Ready? Pending? which node?
kubectl -n bank get events --sort-by=.lastTimestamp | tail -20
```
Read the three conditions: `AbleToScale` (can it act, is it in backoff), `ScalingActive` (does it have a valid metric), `ScalingLimited` (hitting min or max).

## 4. Root cause
HPA is a control loop on a delayed, averaged, request-relative metric. It fails (A, B) when it has no metric, is capped (D) or oscillates (C) when the limits/behaviour are wrong, lags (E) because every stage has latency, and **can only add pods, not add the things pods depend on** (F: DB connections, downstream rate limits, nodes).

## 5. Fix
A: restore metrics-server, alert on APIService unavailable. B: requests on every container (LimitRange / Kyverno policy). C: `behavior.scaleDown` window and policies, sensible target. D: raise `maxReplicas` after checking the DB budget and node capacity, alert on `ScalingLimited`. E: headroom, higher minimum before peaks, KEDA cron, faster startup, node headroom. F: connection pooler, pool and `maxReplicas` budget.

## 6. Prevention
- Requests and limits reviewed from real usage (VPA in recommendation mode helps). Do not run VPA `Auto` and HPA on CPU for the same workload.
- HPA + PDB + topology spread + node autoscaling (Karpenter) as one design; minimum replicas >= 2 for availability, not for load.
- Alerts: HPA `<unknown>`; at max for > 15 min (`kube_horizontalpodautoscaler_status_desired_replicas >= kube_horizontalpodautoscaler_spec_max_replicas`); replica changes per hour (flap detector); metrics APIService down; DB connections / `max_connections` above 80%.
- Load test before peak days: find the target utilization, the DB limit and the lag. Record the numbers in the runbook.
- Do not set `replicas:` in Git when an HPA exists (this chart already omits it when `hpa.enabled`), and never two HPAs on one Deployment.

## 7. Interview: 30-second answer
"HPA compares average CPU usage with the pod's CPU *request* and sets replicas to `ceil(current x usage / target)`, checking every 15 seconds. In production I've seen it fail in a few predictable ways. No metrics: metrics-server is down or there's no request, the target shows `<unknown>` and nothing scales. Capped: `ScalingLimited TooManyReplicas`, so I raise `maxReplicas`, but only after checking the DB connection budget. Flapping: I add a scale-down stabilization window and policies. Lag: metrics delay plus JVM start plus node provisioning is a minute or more, so for known peaks I raise the minimum or scale on a leading signal with KEDA. And scaling the app doesn't scale the database: pods times pool size can exceed `max_connections`, so I'd put PgBouncer or RDS Proxy in front and budget connections per replica."

## 8. Interview: commands to show
`kubectl get hpa -w`, `kubectl describe hpa` (Conditions + Events), `kubectl top pods`, `kubectl get apiservice v1beta1.metrics.k8s.io`, `kubectl get deploy -o jsonpath='{..resources}'`, `kubectl get events --sort-by=.lastTimestamp`, `kubectl logs | grep "too many clients"`, `SHOW max_connections` / `pg_stat_activity` in psql.

## 9. Interview: likely follow-up questions with answers
- **HPA says `<unknown>`, walk me through it.** `describe hpa` for the message; `kubectl top pods` (metrics API); APIService status; resource requests on every container; pods Ready? Then metrics-server logs (`kubectl -n kube-system logs deploy/metrics-server`) for kubelet TLS or network errors.
- **Why did it jump straight to max?** Usage over request is a ratio. With a small request (100m) a short burst is hundreds of percent. `ceil(2 x 900/70)` is far above max, so it is capped.
- **Why does it not scale down?** 300 s stabilization (uses the highest recommendation of the window), a metric that does not fall (JVM memory), min replicas, or a periodic spike. Check `ScalingLimited` and the target number.
- **Flapping: what do you tune?** `behavior.scaleDown.stabilizationWindowSeconds` and `policies`, the target utilization (leave headroom), `minReplicas`, and the metric itself (smooth or use RPS).
- **How would you handle a known traffic peak (salary day, sale)?** Scheduled/cron scaling (KEDA cron scaler or pre-scaling `minReplicas` in the release), warmed nodes (Karpenter headroom/overprovisioning), load test before, DB capacity increase and pooler checked.
- **CPU or memory?** CPU for stateless web services. Memory is a poor HPA signal for a JVM (heap is reserved and rarely shrinks) and for caches. Better: RPS, queue depth, latency (custom/external metrics).
- **HPA vs VPA vs KEDA vs Cluster Autoscaler/Karpenter?** HPA: replica count from metrics. VPA: request/limit sizing (restarts pods unless in-place resize is used). KEDA: event/queue/cron triggers, can scale to zero, creates an HPA underneath. CA/Karpenter: nodes.
- **New pods are Pending, HPA keeps asking.** Not an HPA problem: no node capacity (scenario 06), PDB/affinity/topology constraints, quotas. Fix with node autoscaling, right-sized requests, ResourceQuota review.
- **Scale-out made the outage worse. Why?** More pods = more DB connections, more cold starts, more load on a shared dependency (retries, cache misses). Protect dependencies: pool budget, circuit breakers, rate limits, bulkheads.
- **Does HPA need readiness probes?** Yes: unready pods are excluded from the metrics, and a pod is only useful when it can take traffic. A DB-aware readiness (as in this app) stops a pod without a DB connection from receiving traffic.
- **I delete a pod by hand: who brings it back?** The ReplicaSet (desired vs actual replica count). The HPA only edits the Deployment's replica count from metrics; see section G. PDBs do not block a plain `delete`, only evictions.
- **Two HPAs on one Deployment?** They fight (`AmbiguousSelector`/conflicting replica counts). One HPA per target; multiple metrics go in one HPA (it takes the largest result).
