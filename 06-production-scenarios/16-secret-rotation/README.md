# Scenario 16: Secret rotation (DB password) without downtime

> **Tools.** Open source: External Secrets Operator, Reloader (restarts on Secret change), Vault/OpenBao dynamic secrets. Banks: HashiCorp Vault Enterprise / CyberArk / **AWS Secrets Manager** with automatic rotation (RDS rotation Lambda) + Secrets Store CSI; rotation evidence for audit (RBI). Interview line: "Rotation is a two-step dance, never one."
> **Local vs EKS.** EKS: Secrets Manager rotates the RDS password; pods get it via CSI driver (volume) or External Secrets; apps must re-read or be restarted. IRSA scopes who may read it.

## 1. What users saw
Nothing: 12/12 requests were 200 at every step. The danger was a **restarted pod failing** in the middle of the rotation.

## 2. How to do it (and the trap)
```bash
NEW=$(openssl rand -hex 16)
kubectl -n bank create secret generic bank-db-v2 --from-literal=password="$NEW"          # 1. new Secret
kubectl -n bank exec postgres-0 -- sh -c "psql -U \$POSTGRES_USER -d \$POSTGRES_DB -c \"ALTER ROLE \$POSTGRES_USER PASSWORD '$NEW'\""   # 2. change the DB password
#   TRAP: from now on any NEW connection with the old password fails.
kubectl -n bank delete pod <one api pod>               # 3. a pod restarts -> NotReady
helm upgrade devops-bank devops-bank -n bank -f devops-bank/values-prod.yaml --set api.dbSecretName=bank-db-v2 --atomic --wait   # 4. rolling restart onto the new Secret
kubectl -n bank patch secret bank-db -p '{"data":{"password":"<base64 NEW>"}}'            # 5. make the default Secret match
helm upgrade devops-bank devops-bank -n bank -f devops-bank/values-prod.yaml --atomic --wait   #    back to default values, rolling restart again
kubectl -n bank delete secret bank-db-v2
```

## 3. Investigate (what we saw)
```bash
kubectl -n bank get pods -l app=accounts-api        # restarted pod 0/1 Running
kubectl -n bank logs <pod> | grep FATAL             # PSQLException: FATAL: password authentication failed for user "bankuser"
kubectl -n bank get deploy accounts-api -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="DB_PASSWORD")].valueFrom.secretKeyRef.name}'
```
Existing pods kept working: env vars are fixed at container start, and their pooled connections were already authenticated.

## 4. Root cause (of the trap)
Changing a Secret does **not** change running pods (env vars are read once at start), and changing the DB password invalidates the old one for all new connections. Between "DB changed" and "app switched", every restart, reconnect or scale-out fails authentication.

## 5. Fix / the safe procedure
Prefer **dual credentials** (no trap): create user B with the same grants, switch the app to B (rolling), then retire user A (that's how Secrets Manager "alternating users" rotation works). With a single user, minimise the window: new Secret first, DB change, immediate rolling restart, and `--atomic`.

## 6. Prevention
- Use a secrets manager with managed rotation and an audit log; apps read the secret at start and on auth failure (retry once with the fresh secret).
- Reloader/CSI rotation + `checksum` annotation so a Secret change triggers a rolling restart.
- Short-lived dynamic DB credentials (Vault) where possible; alert on authentication failures.
- Never put the password in values files or Git; rotate on schedule and on staff exit.

## 7. 30-second answer
"Rotating a DB password has two moving parts: the database and every client. Pods read Secrets once at start, so after changing the DB password any restarted pod fails with 'password authentication failed'. We reproduced that, and fixed it with a rolling Helm release that points the API to the new Secret, then made the default Secret consistent. In production I'd use alternating users or Secrets Manager's managed rotation so there is no failure window, plus Reloader or CSI so apps pick up changes."

## 8. Commands to show
`kubectl create secret`, `kubectl get secret -o yaml` (base64, not encrypted), `kubectl logs | grep FATAL`, `helm upgrade --atomic`, `kubectl rollout status`, `kubectl get deploy -o jsonpath` (secretKeyRef).

## 9. Follow-up questions
- **Env var vs volume mount?** Volumes update in place (about a minute, not for subPath) but the app must re-read; env needs a restart.
- **Is a Secret encrypted?** Base64 only; enable etcd encryption (EKS: KMS envelope encryption) and restrict RBAC.
- **How do you trigger a restart on Secret change?** Checksum annotation, Reloader, or a rolling `helm upgrade`.
- **Where does Postgres get its password?** `POSTGRES_PASSWORD` only matters when the data directory is first created; later changes need `ALTER ROLE`.
- **What about audit?** Who read/rotated the secret (CloudTrail on Secrets Manager, K8s audit logs).
