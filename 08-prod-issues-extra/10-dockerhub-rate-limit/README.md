# Extra 10: Pods can't start because the public registry says "too many requests" (Docker Hub limits)

> **Source (real change that broke clusters).** Red Hat: [Mitigate impact of Docker Hub pull request limits](https://www.redhat.com/en/blog/mitigate-impact-of-docker-hub-pull-request-limits) (30 Oct 2020); Google Cloud: [Preparing deployments for Docker Hub limits](https://cloud.google.com/blog/products/containers-kubernetes/mitigating-the-impact-of-new-docker-hub-pull-request-limits).
> **Tools.** Open source: Harbor, Zot, `skopeo`, `crane`, Spegel (node-to-node cache). Banks: **ECR only** (pull-through cache for public images), images scanned and signed, no direct pulls from the internet. Interview line: "Production never pulls from a registry we don't control."
> **Local vs EKS.** Extends [06 scenario 05](../../06-production-scenarios/05-imagepullbackoff) (wrong tag) and [EKS 05](../../07-eks/scenarios/05-ecr-pull-auth) (ECR auth). This one is "the registry is fine, but it refuses us".

## 1. What users saw
New pods stuck in `ErrImagePull` / `ImagePullBackOff` with **`429 Too Many Requests`**, during scale-out or node replacement, i.e. exactly when you need capacity. CI builds also failed.

## 2. How it happens (Red Hat page, Nov 2020 rules)
Docker Hub limited pulls to **100 per 6 hours per IP for anonymous users** (200 for free logged-in accounts). Every node in a cluster behind one NAT gateway **shares one IP**. A pull is counted **even if the image is already cached**, and `imagePullPolicy: Always` (or a rollout) re-checks the registry. (Limits have changed since; check Docker's current numbers.)

## 3. Investigate
```bash
kubectl get pods -A | grep -E "ErrImagePull|ImagePullBackOff"
kubectl describe pod <pod> | grep -A3 -i "toomanyrequests\|429"
# message: "toomanyrequests: You have reached your pull rate limit"
kubectl get pods -A -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' | sort -u | grep -v "dkr.ecr"
# which images come from the public internet?
```

## 4. Root cause
Hidden dependency on a **public** registry, plus many nodes sharing one egress IP.

## 5. Fix
Short term: create an image pull secret with a paid Docker account, or copy the needed images into ECR. Long term: mirror every image we run.
```bash
skopeo copy --all docker://docker.io/library/postgres:16-alpine docker://<acct>.dkr.ecr.ap-south-1.amazonaws.com/postgres:16-alpine
helm upgrade devops-bank 03-helm/devops-bank -n bank -f values-prod.yaml --set image.repository=<ecr>/... --atomic --wait
```

## 6. Prevention
- ECR as the only source; **ECR pull-through cache** for upstream registries; SCP/Kyverno policy that rejects images not from our registry.
- Pin by digest; sign images (cosign) and verify at admission.
- `imagePullPolicy: IfNotPresent` with immutable tags.
- Pre-pull / bake common images into the AMI for faster scale-out.
- Scan everything (ECR scan on push, Trivy in CI).

## 7. Interview: 30-second answer
"When Docker Hub introduced pull limits in November 2020, clusters behind one NAT IP started getting 429 errors on new pods, because every pull counts even when cached. In a bank nothing in production pulls from the public internet: images are mirrored into ECR, via pull-through cache, scanned and signed, and admission policy rejects any other registry."

## 8. Interview: commands to show
```bash
aws ecr create-pull-through-cache-rule --ecr-repository-prefix dockerhub --upstream-registry-url registry-1.docker.io --credential-arn <secret>
kubectl get pods -A -o jsonpath='{..image}' | tr ' ' '\n' | sort -u
```
```yaml
# Kyverno: only our registry
validationFailureAction: Enforce
validate: { pattern: { spec: { containers: [ { image: "<acct>.dkr.ecr.ap-south-1.amazonaws.com/*" } ] } } }
```

## 9. Likely follow-ups
- **Why did already-cached images still count?** The kubelet asks the registry for the manifest to check the digest; that request is the "pull".
- **429 vs 401?** 429 = rate limit; 401 = auth wrong (see EKS scenario 05).
- **Supply-chain angle?** Also a security issue: a public tag can change under you. Mirror + digest + scan.
