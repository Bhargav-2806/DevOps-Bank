# Scenario 08: CreateContainerConfigError (Secret missing or renamed)

> **Tools.** Open source: External Secrets Operator, Sealed Secrets, SOPS, Vault/OpenBao. Banks: HashiCorp Vault Enterprise / CyberArk, or AWS Secrets Manager + Secrets Store CSI driver with KMS. Interview line: "The Kubernetes Secret is just a delivery object; the source of truth must be a secrets manager with audit."
> **Local vs EKS.** EKS: Secrets Manager + Secrets Store CSI/IRSA; a "missing secret" there is often an IAM permission or a sync lag, and the CSI pod mount error looks different (`FailedMount`).

## 1. What users saw
Nothing (15/15 = 200); old pods kept the secret in their environment. The new pod could not start.

## 2. How to break it
(The API has its own `api.dbSecretName`, so Postgres is not disturbed.)
```bash
helm upgrade devops-bank devops-bank -n bank -f devops-bank/values-prod.yaml --set api.dbSecretName=bank-db-rotated --timeout 25s
```

## 3. Investigate
```bash
kubectl -n bank get pods -l app=accounts-api       # new pod: 0/1 CreateContainerConfigError  (never "Running": container was not even created)
kubectl -n bank describe pod <pod> | sed -n '/Events/,$p'
#  Warning Failed  Error: secret "bank-db-rotated" not found
kubectl -n bank get secrets                        # only bank-db exists
kubectl -n bank get deploy accounts-api -o yaml | grep -B2 -A3 secretKeyRef
```
Note the contrast: **CreateContainerConfigError** = config problem before start (missing Secret/ConfigMap/key). **CrashLoopBackOff** = it started and died. **ImagePullBackOff** = no image.

## 4. Root cause
The pod spec references Secret `bank-db-rotated` (`secretKeyRef`), which does not exist in namespace `bank` (never created, wrong namespace, or deleted). kubelet cannot build the container environment and retries.

## 5. Fix
Create the Secret (or fix the reference) and the pod starts by itself on the next retry; here we rolled back with `helm rollback`.
```bash
kubectl -n bank create secret generic bank-db-rotated --from-literal=password='...'   # only if it should exist
```

## 6. Prevention
- Secrets are managed outside Helm by a pipeline/operator; the chart only references the name. Add a Helm pre-install/upgrade check (hook or `lookup`) that fails early if the Secret is absent.
- `--atomic` rolls the release back; alert on `CreateContainerConfigError`.
- Optional keys only when a default is safe (this app has no password default on purpose: fail fast).
- Never commit secrets; rotate through a secrets manager (see scenario 16).

## 7. 30-second answer
"CreateContainerConfigError means kubelet couldn't assemble the container's config, almost always a missing Secret or ConfigMap or key. `describe pod` names the exact object: secret 'bank-db-rotated' not found. Existing pods kept running because env vars were already injected, so users were fine. I rolled back and then create or fix the secret via the secrets pipeline. Prevention: an early check in the deploy and an alert on this status."

## 8. Commands to show
`kubectl get pods`, `kubectl describe pod`, `kubectl get secrets`, `kubectl get deploy -o yaml | grep secretKeyRef`, `helm rollback`.

## 9. Follow-up questions
- **Env vs volume secret?** Missing secret in a volume gives `FailedMount` and the pod stays `ContainerCreating`; env gives `CreateContainerConfigError`.
- **Do running pods notice a deleted secret?** Env: no (until restart). Volume: file stays until updated; kubelet syncs changes (not subPath).
- **Why not base64 in values.yaml?** Base64 is encoding, not encryption; it lands in Git and in `helm get values`.
- **Is a K8s Secret encrypted?** Only at rest if etcd encryption/KMS is enabled (EKS: envelope encryption with KMS).
- **Typo in key name?** Same error: `couldn't find key password in Secret`.
