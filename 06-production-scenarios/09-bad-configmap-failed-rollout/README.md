# Scenario 09: Bad ConfigMap in prod + failed rollout with automatic rollback (DB connectivity)

> **Tools.** Open source: Helm (`--atomic`), Argo Rollouts (canary/analysis), kubeconform/Polaris. Banks: change windows + approval, Helm/OpenShift GitOps with audit, canary via service mesh or Argo Rollouts. Interview line: "A good release process makes a bad config harmless: readiness + atomic rollback."
> **Local vs EKS.** Same. On EKS also check security groups / NACLs / RDS endpoint if the DB host is right but unreachable.

## 1. What users saw
Nothing (15/15 = 200). The release was marked failed and rolled back by Helm after 60 s.

## 2. How to break it (typo in DB host)
```bash
helm upgrade devops-bank devops-bank -n bank -f devops-bank/values-prod.yaml \
  --set api.dbHost=postgress --atomic --wait --timeout 60s
```

## 3. Investigate
```bash
kubectl -n bank get pods -l app=accounts-api       # new pod 0/1 Running (alive but NOT ready), old pods 1/1
kubectl -n bank get cm accounts-api-config -o jsonpath='{.data.DB_HOST}'      # postgress   <- typo
kubectl -n bank describe pod <new> | sed -n '/Events/,$p'
#  Unhealthy: Readiness probe failed: HTTP probe failed with statuscode: 503
kubectl -n bank logs <new> | grep -i UnknownHost
#  Caused by: java.net.UnknownHostException: postgress
helm -n bank history devops-bank
#  22 failed   Upgrade "devops-bank" failed: resource Deployment/bank/accounts-api not ready ... context deadline exceeded
#  23 deployed Rollback to 21                 <- Helm rolled back by itself
```
Key difference from crash scenarios: the process **runs**, readiness is **503** because the DB check fails, the pod gets no traffic and is NOT restarted (see scenario 04).

## 4. Root cause
A ConfigMap value (`DB_HOST`) was wrong. The ConfigMap is injected as env vars, a checksum annotation on the Deployment made it a rolling update, and the readiness probe (which includes the DB check) never passed. Rolling update therefore never replaced the old pods (maxUnavailable 0), and `--atomic` rolled back at the timeout.

## 5. Fix
Automatic: `--atomic` restored revision 21 (DB_HOST=postgres). Manual equivalent: `helm rollback devops-bank <good>`. Then correct the value and redeploy.

## 6. Prevention
- `--atomic --wait --timeout` (done), readiness that checks the DB (done), `maxUnavailable: 0` (done).
- Validate config in CI: `helm template | kubeconform`, and a smoke test against a pre-prod/canary.
- Peer review + change approval for prod values; keep values in Git; use `helm diff` before upgrade.
- Canary rollout with automated analysis (Argo Rollouts) where risk justifies it.

## 7. 30-second answer
"I changed a ConfigMap value wrongly: DB host with a typo. The new pod started but readiness failed because the DB check got UnknownHostException, so it received no traffic, and the old pods kept serving. Helm `--atomic` rolled the release back at the timeout, and helm history shows failed then rolled back. The safety net is readiness including the dependency, maxUnavailable zero, and atomic upgrades; process-wise a CI check and a canary."

## 8. Commands to show
`helm upgrade --atomic --wait`, `helm history`, `kubectl get pods -w`, `kubectl get cm -o jsonpath`, `kubectl describe pod`, `kubectl logs`, `curl .../actuator/health/readiness`.

## 9. Follow-up questions
- **Why did the pod restart count stay 0?** Readiness failure never restarts; only liveness does.
- **ConfigMap change and running pods?** Env vars don't update; the checksum annotation forces a rollout (volume-mounted configs update in place).
- **Rollback and a DB schema change?** Helm can't undo data changes: use expand/contract migrations.
- **What if the host is right but unreachable?** Check Service/endpoints, NetworkPolicy (scenario 12), DNS (scenario 11), security groups.
- **Timeout choice?** Larger than startup + readiness budget, smaller than your change window.
