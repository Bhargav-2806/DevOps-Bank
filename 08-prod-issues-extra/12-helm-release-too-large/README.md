# Extra 12: `helm upgrade` fails because the release Secret is too big (recurring, not one famous outage)

> **Honest note.** This is a well-known recurring Helm failure, not a single published bank incident. Sources: [Helm community PR on large releases](https://github.com/helm/community/pull/256/files), [Big Bang Keycloak issue](https://repo1.dso.mil/big-bang/product/packages/keycloak/-/issues/228), [Azure Service Operator design note](https://azure.github.io/azure-service-operator/design/adr-2023-02-helm-chart-size-limitations/), [fix guide](https://lucaberton.com/blog/fix-helm-release-secret-too-large/). The 1 MiB limit is Kubernetes/etcd's object size limit.
> **Tools.** Open source: `helm diff`, `helm-mapkubeapis`, Flux/Argo CD. Banks: Helm only (this project), charts kept small, CRDs and big files separated. Interview line: "Helm stores every release revision as a Secret, so the release must stay small."
> **Local vs EKS.** Same on KIND and EKS. Pair with [06 scenario 15 (pending-upgrade)](../../06-production-scenarios/15-helm-pending-upgrade): there Helm state was stuck; here it can't even be saved.

## 1. What users saw
During a release: `helm upgrade` fails with an error like `Secret "sh.helm.release.v1.<name>.v<N>" is invalid: data: Too long` or `413 Request Entity Too Large`. The change window is lost; if it was a fix for an incident, that hurts.

## 2. How it happens
Helm saves each revision (chart templates + values + rendered manifest, compressed) in a Secret `sh.helm.release.v1.<release>.vN`. Objects bigger than about **1 MiB** are rejected by Kubernetes. It grows when a chart embeds big files (dashboards, SQL, certificates, large ConfigMaps) or many CRDs.

## 3. Investigate
```bash
helm upgrade devops-bank 03-helm/devops-bank -n bank -f values-prod.yaml --dry-run | wc -c
kubectl -n bank get secrets -l owner=helm -o custom-columns=NAME:.metadata.name,SIZE:.data.release | head
kubectl -n bank get secret sh.helm.release.v1.devops-bank.v12 -o jsonpath='{.data.release}' | wc -c
helm history devops-bank -n bank
helm template 03-helm/devops-bank -f values-prod.yaml | wc -c
```

## 4. Root cause
Too much content inside the chart relative to the Secret size limit (our chart already embeds `files/index.html`, `schema.sql`, `data.sql`: small now, but this is how it starts).

## 5. Fix
Move large payloads out of the chart: mount them from an image, S3 or a separately managed ConfigMap; keep CRDs in a `crds/` directory or a separate release; split into several releases (umbrella chart); do not embed binary files. Old revisions: `--history-max 10` (default 10 in recent Helm) to keep etcd small. Do **not** delete release Secrets by hand during an incident unless you understand that you lose rollback history.

## 6. Prevention
- CI check: `helm template | wc -c` and fail above a threshold (e.g. 500 KB).
- `--history-max` set explicitly; `helm lint`, `helm diff` in the pipeline.
- Large data (SQL seeds, dashboards) lives in the app image or object storage with a checksum.
- Monitor etcd size and apiserver request size errors.

## 7. Interview: 30-second answer
"Helm stores each release revision as a Kubernetes Secret, and Kubernetes rejects objects over about 1 MiB, so charts that embed big files or lots of CRDs can't be upgraded: you get 'Too long' or 413. I keep charts small with a CI size check, split CRDs or big payloads into separate releases or out of the chart, set history-max, and never hand-delete release Secrets because that destroys rollback history."

## 8. Interview: commands to show
```bash
helm get manifest devops-bank -n bank | wc -c
kubectl -n bank get secret -l owner=helm,name=devops-bank
helm upgrade ... --history-max 10 --atomic --wait
```

## 9. Likely follow-ups
- **Why Secrets?** Helm 3 default storage driver; alternatives are ConfigMap or SQL, but those don't remove the per-object limit for ConfigMap.
- **Rollback after the failure?** The previous revision is still intact; `helm rollback` works. A failed upgrade leaves the old revision deployed.
- **Why not Argo CD/Flux?** The bank rule here is Helm only; GitOps tools hit the same limit when they call Helm.
