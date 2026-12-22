# Scenario 14: HPA scaling (works, and why it sometimes doesn't)

> **Tools.** Open source: HPA, KEDA (event/queue based), metrics-server, Prometheus Adapter, Karpenter/Cluster Autoscaler for nodes. Banks: HPA + KEDA (HDFC's payment hub uses KEDA), capacity-planned node groups, load tests before peak days. Interview line: "HPA scales pods; something else must scale nodes."
> **Local vs EKS.** Same HPA; on EKS Karpenter/CA add nodes when new pods go Pending. Metrics: metrics-server or Prometheus Adapter; CloudWatch for node level.

## 1. What users saw
Normal latency; capacity grew by itself under load.

## 2. How to break it
**A. Scale-up under load** (port-forward to each API pod, since `/simulate/*` is not on the ingress):
```bash
for P in $(kubectl -n bank get pods -l app=accounts-api -o name); do kubectl -n bank port-forward $P 1830X:8080 & done
curl "localhost:18301/simulate/cpu-spike?seconds=150&threads=2"   # and the other pod
kubectl -n bank get hpa accounts-api -w
```
**B. HPA that cannot scale:** a Deployment with no CPU request (done in a throw-away namespace):
```bash
kubectl create ns scratch
kubectl -n scratch create deployment noreq --image=postgres:16-alpine -- sleep 3600
kubectl -n scratch autoscale deployment noreq --cpu 50% --min=1 --max=3
```

## 3. Investigate
**A (observed):** before: `cpu: 15%/70%`, 2 replicas. Within 30 s of load: 4 replicas (max), events `SuccessfulRescale: New size: 4; reason: cpu resource utilization (percentage of request) above target`. New pods: `0/1` for about 30 s (JVM start), then `1/1`.
```bash
kubectl -n bank get hpa; kubectl -n bank describe hpa accounts-api      # Conditions + Events
kubectl top pods -n bank                                                 # needs metrics-server
kubectl -n bank get deploy accounts-api -o jsonpath='{.spec.template.spec.containers[0].resources}'
```
**B (observed):** `TARGETS cpu: <unknown>/50%`, condition `ScalingActive False  FailedGetResourceMetric`, events `FailedGetResourceMetric ... no metrics returned from resource metrics API` / `did not receive metrics for targeted pods`. (With metrics present but no request the message becomes `missing request for cpu`.)

## 4. Root cause
HPA computes `usage / request`. A: usage above 70% of the 100m request -> scale up. B: no request (or metrics-server down/pods not ready) -> no ratio -> HPA does nothing (`<unknown>`).

## 5. Fix
B: set CPU requests on the container (and confirm `kubectl top pods` works). Other causes of "HPA not scaling": metrics-server missing/failing (`kubectl get apiservice v1beta1.metrics.k8s.io`), `maxReplicas` reached, pods stuck Pending (no node capacity), target on the wrong Deployment, stabilization window (scale-down waits 5 min by default).

## 6. Prevention
- Requests on every container (enforce with LimitRange/policy); HPA + PDB + enough node capacity (Karpenter).
- Alert on `<unknown>` targets and on HPA at max for long periods.
- Load test to choose target utilization and min replicas; JVM start time matters (scale-up is not instant).
- Scale on better signals (RPS/queue via KEDA) if CPU is a poor proxy.

## 7. 30-second answer
"HPA compares average CPU usage against the pod's CPU *request*. We pushed CPU on both API pods and the HPA went from 2 to 4 replicas within about 30 seconds; new pods needed another 30 s to become Ready, so scale-up is not instant. When an HPA shows `<unknown>`, I check requests, metrics-server and pod readiness. For nodes, Karpenter or the Cluster Autoscaler must add capacity when new pods go Pending."

## 8. Commands to show
`kubectl get hpa -w`, `kubectl describe hpa`, `kubectl top pods`, `kubectl get apiservice v1beta1.metrics.k8s.io`, `kubectl get pods`.

## 9. Follow-up questions
- **HPA vs VPA vs KEDA?** HPA = replicas by metrics; VPA = request sizing; KEDA = scale on events/queues (also to zero).
- **Why did it jump to the max?** `desired = ceil(current x usage/target)`; at ~190% vs 70% it wants about 6, capped at 4.
- **Scale-down?** Stabilization window 300 s to avoid flapping.
- **HPA + restarts?** After a restart the JVM start CPU burst can trigger a scale-out (seen in scenario 03).
- **Cluster full?** HPA adds pods that stay Pending (scenario 06); node autoscaler must react.
- **More HPA production cases** (metrics-server down, flapping, maxReplicas hit, scaling lag, DB connection exhaustion)? See [scenario 23](../23-hpa-production-scenarios).
