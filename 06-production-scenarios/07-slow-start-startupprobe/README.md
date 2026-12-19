# Scenario 07: Slow JVM start killed by probes (startupProbe)

> **Tools.** Open source: Kubernetes probes, CDS/AppCDS and Spring AOT to cut start time. Banks: same probes + APM start-time baselines (Dynatrace). Interview line: "Don't loosen liveness to survive slow starts, add a startupProbe."
> **Local vs EKS.** Same. On EKS cold nodes (image pull + JVM warm-up) make start slower, so probe budgets need headroom.

## 1. What users saw
Nothing (old pods kept serving). The new pod never became Ready and restarted over and over.

## 2. How to break it
The app can delay its HTTP port with `STARTUP_DELAY_SECONDS`. The chart's startupProbe allows 30 x 5s = **150 s**; we ask for 200 s:
```bash
helm upgrade devops-bank devops-bank -n bank -f devops-bank/values-prod.yaml --set api.startupDelaySeconds=200 --timeout 20s
```

## 3. Investigate
```bash
kubectl -n bank get pods -l app=accounts-api -w      # new pod 0/1 Running ... after ~150s RESTARTS=1
kubectl -n bank get events --field-selector involvedObject.name=<pod> --sort-by=.lastTimestamp
#  Killing: Container api failed startup probe, will be restarted
kubectl -n bank logs <pod> --previous | tail -3
#  [simulate] Slow start: sleeping 200s before the HTTP port opens     <- app was not broken, just slow
kubectl -n bank get deploy accounts-api -o jsonpath='{.spec.template.spec.containers[0].startupProbe}'
#  failureThreshold 30, periodSeconds 5  => 150 s budget
```
Clue: the process is alive, logs show normal slow start, no error, exit code 143 / probe kill events.

## 4. Root cause
Startup took longer (200 s) than the startupProbe budget (150 s). kubelet declares the container failed and restarts it, and the next start is slow again, so it never gets Ready. Without any startupProbe the *liveness* probe would do the same much sooner (about 30 s) and the pod would loop forever.

## 5. Fix
Rollback (done). Then either fix why start is slow (DB wait, class scanning, CPU limits too low, cold image pull) or raise `failureThreshold`/`periodSeconds` of the **startupProbe** (not liveness).

## 6. Prevention
- Measure real start time in prod-like conditions, set the startupProbe budget to about 2x p99 start time.
- Keep liveness strict and cheap; startupProbe protects slow starters.
- Check CPU limits (a throttled JVM starts slowly), and `--atomic --wait` with a timeout above the probe budget.
- Alert on restarts during rollout and on start time regression.

## 7. 30-second answer
"A slow-starting app gets killed if liveness starts judging it too early. The fix is a startupProbe: liveness and readiness are disabled until it succeeds, and it has its own big budget. We set 30 x 5 s. I forced a 200-second start and saw 'failed startup probe, will be restarted' at 150 seconds, with logs showing a normal slow start, so the app wasn't broken. Prod stayed up on the old pods, I rolled back and would either speed up the start or raise the startupProbe threshold."

## 8. Commands to show
`kubectl get pods -w`, `kubectl get events --sort-by=.lastTimestamp`, `kubectl logs --previous`, `kubectl get deploy -o jsonpath` (probe config), `helm rollback`.

## 9. Follow-up questions
- **Startup vs liveness vs readiness?** Startup: has it started? Liveness: stuck? Readiness: take traffic?
- **Why not a big `initialDelaySeconds` on liveness?** It delays failure detection forever, even for healthy restarts; startupProbe only applies at start.
- **Budget formula?** failureThreshold x periodSeconds.
- **Slow start causes?** DB migration/connection waits, CPU throttling, big classpath, cold image, JIT.
- **Rollout speed impact?** Each new pod takes that long; so does autoscaling response. Consider warm pools or faster start (AppCDS, native image).
