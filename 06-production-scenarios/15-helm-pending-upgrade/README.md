# Scenario 15: Helm release stuck in `pending-upgrade` (+ a server-side-apply conflict)

> **Tools.** Open source: Helm, Argo CD/Flux (their controllers retry and reconcile), helm-diff. Banks: pipelines (Jenkins/GitHub Enterprise/Harness) with locked deploy jobs and change records; OpenShift GitOps. Interview line: "Helm keeps its state in Secrets in the cluster; a dead client leaves a lock behind."
> **Local vs EKS.** Same. In CI the usual cause is a cancelled job, a runner dying, or a timeout; keep deploy jobs non-cancellable and idempotent.

## 1. What users saw
Nothing wrong yet, but the deploy pipeline was blocked: **"another operation (install/upgrade/rollback) is in progress"**. Kubernetes kept rolling pods on its own because the manifest had already been applied.

## 2. How to break it
Kill Helm while it is upgrading (simulates a CI runner dying / Ctrl-C):
```bash
cd 03-helm
helm upgrade devops-bank devops-bank -n bank -f devops-bank/values-prod.yaml --set api.startupDelaySeconds=3 --atomic --wait &
sleep 6; kill -9 $!
```

## 3. Investigate
```bash
helm -n bank history devops-bank
#  26 deployed        Upgrade complete
#  27 pending-upgrade Preparing upgrade        <- the lock
helm -n bank upgrade ... 
#  Error: UPGRADE FAILED: another operation (install/upgrade/rollback) is in progress
kubectl -n bank get secrets -l owner=helm,name=devops-bank        # sh.helm.release.v1.devops-bank.v27   pending-upgrade
kubectl -n bank get pods; kubectl -n bank rollout status deploy/accounts-api    # the real state of the workload
```

## 4. Root cause
Helm 3/4 stores each release revision as a Secret (`sh.helm.release.v1.<name>.vN`). An upgrade first writes the new revision as `pending-upgrade`. If the client dies before it records `deployed` or `failed`, nobody updates the Secret and every later operation sees the lock.

## 5. Fix
1. Look at the workload first (is the new version healthy or not?).
2. `helm -n bank rollback devops-bank <last deployed revision> --wait` clears the pending state (revision 27 became `superseded`).
3. Re-run the upgrade (or leave the rollback if the new version was bad).
4. Last resort if rollback refuses: delete only the pending release Secret `kubectl -n bank delete secret sh.helm.release.v1.devops-bank.v27` (the previous `deployed` revision is untouched), then retry. Do not delete older revision Secrets: that erases rollback history.

### Extra incident we hit while fixing it: field ownership conflict (Helm 4)
The rollback failed: `conflict occurred while applying object bank/accounts-api ... conflict with "kube-controller-manager" with subresource "scale"`. Helm 4 uses **server-side apply**; our chart set `replicas` while the **HPA** also changes it, so two managers fought over the field. Fix: in the chart, **do not render `replicas` when the HPA is enabled** (`{{- if not .Values.hpa.enabled }}`), and take over once with `helm upgrade --force-conflicts`. See `ui.yaml` / `api.yaml`.

## 6. Prevention
- Deploy jobs: no cancel-in-progress, `--atomic --timeout`, one deploy per release at a time (concurrency lock).
- Never set `replicas` in a Deployment that an HPA scales.
- Alert on a release stuck in `pending-*` for more than N minutes; keep `helm history --max` reasonable.
- GitOps controllers reconcile and surface this automatically.

## 7. 30-second answer
"Helm stores release state in Secrets. If the client dies mid-upgrade the latest revision stays `pending-upgrade` and Helm refuses new operations. I check the real workload, then run `helm rollback` to the last deployed revision, which clears the lock; as a last resort I delete only the pending release Secret. We also hit a Helm 4 server-side-apply conflict because both the chart and the HPA owned `replicas`; the fix is not rendering replicas when an HPA exists."

## 8. Commands to show
`helm history`, `helm rollback`, `kubectl get secret -l owner=helm`, `kubectl rollout status`, `kubectl get deploy --show-managed-fields`.

## 9. Follow-up questions
- **Where does Helm store state?** Secrets (default) named `sh.helm.release.v1.<release>.v<rev>` in the release namespace.
- **Rollback vs deleting the Secret?** Rollback is clean and recorded; Secret deletion is surgery.
- **`--atomic` and kill -9?** Atomic needs the client alive; a killed client cannot roll back.
- **Helm 3 vs 4 apply?** Helm 4 defaults to server-side apply (field ownership, conflicts); Helm 3 uses client-side three-way merge (drift can go unnoticed).
- **How do GitOps tools differ?** A controller in the cluster, so there's no client to die.
