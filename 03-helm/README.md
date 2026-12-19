# 03-helm: one Helm chart for the whole app

`devops-bank/` = UI + accounts-api + PostgreSQL. Deploy with `./deploy-prod.sh` (Helm only, `--atomic --wait`).
Helm 4 renamed `--atomic` to `--rollback-on-failure`; the old flag still works (deprecation warning).

| File | Purpose |
|---|---|
| `values.yaml` | Safe defaults (1 replica, no HPA/PDB/NetworkPolicy) |
| `values-prod.yaml` | **Prod**: 2 replicas, HPA 2-4, PDB, topology spread, NetworkPolicies, host `localhost` |
| `values-qa.yaml` | Reference only, **never deployed**: shows how QA differs |
| `templates/ui.yaml` | nginx-unprivileged, HTML from ConfigMap, ClusterIP Service |
| `templates/api-config.yaml`, `api.yaml` | ConfigMap + Deployment (startup/liveness/readiness probes) + Service. Config checksum annotation: ConfigMap change = rolling restart |
| `templates/postgres.yaml` | StatefulSet + PVC (uid 70), seed loaded once via initdb ConfigMap |
| `templates/ingress.yaml`, `hpa-pdb.yaml`, `networkpolicy.yaml` | routing, scaling, availability, deny-by-default network |

The DB password is **not** in the chart: `deploy-prod.sh` creates Secret `bank-db` once with `kubectl`. (EKS: Secrets Manager + Secrets Store CSI.)

## Security applied (Pod Security "restricted" on namespace `bank`)
non-root user, `allowPrivilegeEscalation: false`, drop ALL capabilities, `readOnlyRootFilesystem` (+ emptyDir `/tmp`), seccomp RuntimeDefault, no service-account token mounted, deny-by-default NetworkPolicies.

## Commands to remember
```bash
helm lint 03-helm/devops-bank -f 03-helm/devops-bank/values-prod.yaml
helm template devops-bank 03-helm/devops-bank -f 03-helm/devops-bank/values-prod.yaml -n bank | less
./03-helm/deploy-prod.sh                       # upgrade --install --atomic --wait
helm -n bank history devops-bank
helm -n bank rollback devops-bank 2 --wait
helm -n bank get values devops-bank            # what is deployed
```

## Tools: open source vs bank
- Open source: Helm, Kustomize, ArgoCD/Flux. Banks: Helm too (HDFC's payment hub uses it), OpenShift GitOps. We use Helm CLI only for now (CI/CD later).
- Interview line: "Helm gives versioned, templated, rollback-able releases; GitOps adds a Git audit trail on top."

## Local -> EKS
Image from ECR (scanned) instead of `kind load`; `storageClassName: gp3` (EBS CSI) or RDS instead of the Postgres StatefulSet; Secret from Secrets Manager; `service.type`/annotations for NLB; add IRSA annotations on the ServiceAccount.

## Interview: how to explain this
**30 seconds:** "One chart, environment differences only in values files. Prod deploys with `helm upgrade --install --atomic --wait`, so a failed rollout rolls back by itself, and `helm history` plus `helm rollback` give me an audit trail and a one-command undo. Pods are non-root with read-only filesystems, the namespace enforces Pod Security restricted, and the network is deny-by-default. Secrets never touch values files."

**Follow-ups**
- *Why `--atomic`/`--wait`?* Waits for pods Ready; on failure rolls back, so no half-deployed release.
- *Rollback vs `helm uninstall`?* Rollback creates a new revision with the old manifest; PVCs/Secrets outside the chart are untouched.
- *Helm rollback and the database?* It doesn't undo data/schema changes: use backward-compatible migrations.
- *How do you roll pods when only a ConfigMap changes?* The `checksum/config` annotation changes the pod template.
- *Secret in values?* Never: external Secret, or SOPS/External Secrets; the chart only references the name.
- *`helm template` vs `helm lint`?* Template renders YAML; lint checks structure/best practice. Both belong in CI.
- *Where did you hit a real issue?* F5 IC rejected an Ingress with no host; fixed with `ingress.host` in values-prod, rolled out as a new revision.
