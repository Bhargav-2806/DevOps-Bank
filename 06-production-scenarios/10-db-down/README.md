# Scenario 10: Database down (readiness includes the DB check)

> **Tools.** Open source: Patroni/CloudNativePG operators, pgBackRest, postgres_exporter. Banks: Oracle/Db2 or **RDS Multi-AZ / Aurora** with failover, DBA team, backups to a second region, Dynatrace DB monitoring. Interview line: "In a bank the database is not a pod; here a StatefulSet stands in for RDS."
> **Local vs EKS.** RDS failover takes about 60-120 s and DNS flips to the new primary; apps must reconnect (short DNS TTL, connection validation, retries).

## 1. What users saw
The UI page loaded (200, static), but the account list failed: **`/api/accounts` returned 502 Bad Gateway** from the NGINX ingress. No API pod was restarted by the outage.

## 2. How to break it
```bash
kubectl -n bank scale sts postgres --replicas=0
```

## 3. Investigate
```bash
kubectl -n bank get pods -l app=accounts-api       # both 0/1 Running   (alive, NOT ready)
kubectl -n bank get endpoints accounts-api         # ENDPOINTS empty -> ingress has nothing to send to
kubectl -n bank exec <api-pod> -- wget -qO- localhost:8080/actuator/health/readiness   # db component DOWN (probe may even time out)
kubectl -n bank logs <api-pod> | grep -i "Connection refused"     # java.net.ConnectException: Connection refused
kubectl -n bank get sts,pvc                        # postgres 0/0, PVC still Bound (data safe)
kubectl -n bank get events --sort-by=.lastTimestamp | tail         # Unhealthy: Readiness probe failed
curl -i localhost/api/accounts                     # 502 Bad Gateway (server: nginx)
```
Order to read: ingress error -> endpoints empty -> pods NotReady -> readiness shows db DOWN -> DB pod gone.

## 4. Root cause
Postgres is unavailable. The API readiness group includes `db`, so every API pod turns NotReady and is removed from the Service. With zero endpoints the F5 NGINX controller answers 502. Liveness does not include the DB, so no restart storm.

## 5. Fix
```bash
kubectl -n bank scale sts postgres --replicas=1       # (Helm owns replicas: 1; a helm upgrade would also restore it)
```
Recovered in about 9 s after Postgres was Ready; the PVC kept all 4 rows. In real life: RDS failover / restore from snapshot / PITR, and check why it went down (disk full, OOM, maintenance).

## 6. Prevention
- RDS Multi-AZ + automated backups + PITR; tested restores. Connection retry/backoff in the app; short DNS TTL.
- Alerts on DB availability, connections, storage, replication lag **before** the app alerts.
- Keep liveness independent of the DB (done). Consider a friendly "service unavailable" page and a circuit breaker.
- PDB/maintenance windows for DB changes; never edit the DB StatefulSet during business hours.

## 7. 30-second answer
"When the DB went down, the API pods turned NotReady because readiness includes a DB check, so the Service had no endpoints and the ingress returned 502. They were not restarted, since liveness doesn't depend on the DB, which avoids a restart storm. I follow the chain: ingress error, empty endpoints, readiness detail, DB pod. Recovery came in seconds after Postgres returned, with data intact on the PVC. In a bank this is RDS Multi-AZ with failover, and alerts fire on the DB first."

## 8. Commands to show
`kubectl get pods`, `kubectl get endpoints` (or endpointslice), `kubectl exec ... readiness`, `kubectl logs`, `kubectl get sts,pvc`, `curl -i`.

## 9. Follow-up questions
- **502 or 503?** Both appear with ingresses; here F5 NGINX returned 502 when no endpoints exist. Know your controller (ingress-nginx returned 503).
- **Should readiness check the DB at all?** Debated: yes if the pod is useless without it (fail-fast to the load balancer); no if the app can serve cached/degraded responses. Never put it in liveness.
- **Data lost?** No: PVC is separate from the pod.
- **What if the DB is slow, not down?** Connection pool exhaustion, timeouts (`hikari.connection-timeout=3000`), readiness flapping; add timeouts/circuit breakers.
- **RDS failover and the app?** DNS endpoint flips; pooled connections break; app must retry.
