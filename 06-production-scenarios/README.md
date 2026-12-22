# 06-production-scenarios: production incidents on `bank-prod`

Every scenario was **broken for real on the local prod cluster**, investigated, fixed and written up in the 9-part format (`_TEMPLATE.md`): what users saw, how to break it, investigate, root cause, fix, prevention, then the 30-second answer, commands to show and follow-up questions. Each doc also has the open-source vs bank tools lines and the local-vs-EKS note.

Always: `kubectl config use-context kind-bank-prod`, deploy with `03-helm/deploy-prod.sh`, and **restore prod before the next scenario** (the "Fix" section says how). `/simulate/*` endpoints are not on the Ingress: use `kubectl port-forward pod/<name> 18080:8080`.

| # | Scenario | Signal you see | What actually happened in the lab |
|---|---|---|---|
| 01 | [CrashLoopBackOff](01-crashloopbackoff) | `CrashLoopBackOff`, `OOMKilled` exit 137 | 128Mi limit release; rolled back with Helm; users 200 |
| 02 | [Rollout stuck Pending](02-rollout-stuck-pending) | `Pending`, topology spread | Real chart bug found + fixed (`nodeTaintsPolicy: Honor`) |
| 03 | [OOMKilled at runtime](03-oomkilled) | restart, exit 137, kernel `dmesg` | killed at about 200 MB leaked; HPA scaled 2 to 4 after the restart |
| 04 | [Liveness vs readiness](04-liveness-vs-readiness) | `0/1` vs restart | readiness: out of endpoints, 0 restarts; liveness: restart in 30 s |
| 05 | [ImagePullBackOff](05-imagepullbackoff) | `ErrImagePull` | wrong tag; old pods kept serving |
| 06 | [Pending, no capacity](06-pending-no-capacity) | `Insufficient memory` | 8Gi request vs about 5Gi nodes |
| 07 | [Slow start / startupProbe](07-slow-start-startupprobe) | `failed startup probe` | 200 s start vs 150 s budget |
| 08 | [Missing Secret](08-missing-secret) | `CreateContainerConfigError` | `secret "bank-db-rotated" not found` |
| 09 | [Bad ConfigMap + failed rollout](09-bad-configmap-failed-rollout) | readiness 503, `UnknownHostException` | `--atomic` rolled back by itself |
| 10 | [Database down](10-db-down) | `/api` 502, endpoints empty | UI 200, API 502; no restarts; data intact |
| 11 | [DNS failure](11-dns-failure) | `no servers could be reached` | running pods fine, restarted pod NotReady |
| 12 | [NetworkPolicy blocking](12-networkpolicy-blocking) | timeouts, not refused | deleted allow rule; Helm restored it |
| 13 | [Ingress 404 / 502 / hang](13-ingress-404-502-504) | status code per layer | wrong Host 404; no endpoints 502; wrong targetPort + policy = hang |
| 14 | [HPA scaling](14-hpa-scaling) | `<unknown>/50%`, scale events | 2 to 4 pods in 30 s; no-request HPA stuck |
| 15 | [Helm pending-upgrade](15-helm-pending-upgrade) | "another operation in progress" | `kill -9` helm; rollback cleared; Helm 4 SSA conflict fixed in chart |
| 16 | [Secret rotation](16-secret-rotation) | `password authentication failed` | DB-first rotation breaks restarted pods; rolled via Helm |
| 17 | [Node NotReady](17-node-notready) | node `NotReady`, taints | 7 of 55 requests failed in the 40 s window |
| 18 | [Zero-downtime drain](18-zero-downtime-node-maintenance) | `drain`, PDB | 60 of 60 requests 200 |
| 19 | [PVC / storage](19-pvc-and-storage) | `volume node affinity conflict`, PVC Pending | draining the DB node = 502 outage until uncordon |
| 20 | [Eviction (ephemeral storage)](20-eviction-ephemeral-storage) | `Evicted` | pod-level real; node DiskPressure described only (KIND thresholds are 0%) |
| 21 | [Namespace stuck Terminating](21-namespace-stuck-terminating) | `Terminating` | finalizer on a ConfigMap; removed |
| 22 | [Expired TLS certificate](22-expired-tls-certificate) | `certificate has expired`, everything else green | lab steps + cert-manager auto-renew, ESO/Vault/ACM, expiry alerts (written, not yet run) |
| 23 | [HPA in production](23-hpa-production-scenarios) | `<unknown>`, `TooManyReplicas`, flapping, lag, `too many clients` | six HPA failure modes with lab steps (written, not yet run) |

## Suggested order to practise
Start with 04, 01, 05, 08, 09 (pod states), then 10, 11, 12, 13 (traffic), 14, 23, 17, 18, 19 (scale and nodes), then 15, 16, 22, 20, 21. Do one at a time, restore prod, check `curl http://localhost/api/accounts`.

## Not done here (needs AWS): written up in [../07-eks](../07-eks) as theory + illustrative scenarios
VPC CNI IP exhaustion, IRSA/Pod Identity errors, ALB/NLB target health, EBS CSI/AZ issues, Karpenter, EKS upgrades, access entries.
