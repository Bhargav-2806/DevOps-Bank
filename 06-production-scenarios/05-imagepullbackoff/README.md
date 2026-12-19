# Scenario 05: ImagePullBackOff (wrong image tag in a release)

> **Tools.** Open source: Harbor, Docker Hub, Trivy (scan before push). Banks: JFrog Artifactory / ECR with image scanning, signed images, pull-through cache, no public registries. Interview line: "In a bank nodes pull only from the internal registry, so a missing tag is a registry/pipeline problem, not a Kubernetes one."
> **Local vs EKS.** Local: image must be `kind load`ed. EKS: ECR + node/IRSA pull permission; extra causes are expired ECR token, no route to ECR (VPC endpoint), or missing permission.

## 1. What users saw
Nothing: the 2 old pods kept serving (15/15 requests = 200). The deploy never finished, and the on-call saw a new pod in `ImagePullBackOff`.

## 2. How to break it
```bash
cd 03-helm
helm upgrade devops-bank devops-bank -n bank -f devops-bank/values-prod.yaml --set api.image.tag=1.0.99 --timeout 25s
```

## 3. Investigate
```bash
kubectl -n bank get pods -l app=accounts-api
#  accounts-api-7f595f9db5-tsf2q  0/1  ImagePullBackOff   <- new ReplicaSet; old 2 pods still 1/1
kubectl -n bank describe pod <new-pod> | sed -n '/Events/,$p'
#  Failed to pull image "docker.io/devops-bank/accounts-api:1.0.99": failed to resolve reference ... not found
#  Error: ErrImagePull   then   Error: ImagePullBackOff
kubectl -n bank get deploy accounts-api -o jsonpath='{.spec.template.spec.containers[0].image}'
helm -n bank get values devops-bank | grep -A2 image
```
`ErrImagePull` = the pull just failed. `ImagePullBackOff` = kubelet is waiting before retrying (back-off 10s up to 5 min).

## 4. Root cause
The release asked for tag `1.0.99`, which does not exist (typo, or the CI pipeline never pushed it). Nodes cannot resolve the image, so the new pod never starts. Because the strategy is a rolling update with `maxUnavailable: 0` the old version keeps running.

## 5. Fix
`helm rollback devops-bank <last good revision> --wait` (done: new pod went Terminating, 2 old pods untouched). Then deploy the right tag.
Other causes to check when it is not a typo: private registry without `imagePullSecrets`, wrong registry host, `ImagePullPolicy: Always` with no network, rate limits (Docker Hub), architecture mismatch (`exec format error`, that is a crash not a pull error).

## 6. Prevention
- Deploy by **immutable tag or digest** produced by CI, never typed by hand; CI step "does the tag exist in the registry" before `helm upgrade`.
- `--atomic --wait` so a release that never becomes Ready is rolled back automatically.
- Image scanning + signing (cosign/ECR) and an admission policy that allows only the internal registry.
- Pull-through cache so the cluster survives a registry blip.

## 7. Interview: 30-second answer
"ImagePullBackOff means kubelet cannot pull the image and is backing off between retries. `describe pod` Events show the exact reason: tag not found, auth denied, or network. Here a release used a tag that does not exist. Users were fine because the rolling update kept the old pods, and I rolled back with Helm. In a bank the fix is upstream: CI publishes immutable tags and the pipeline verifies the tag exists before deploying."

## 8. Commands to show
`kubectl get pods`, `kubectl describe pod` (Events), `kubectl get deploy -o jsonpath` (image), `helm history`, `helm rollback`, `kubectl get events --sort-by=.lastTimestamp`.

## 9. Follow-up questions
- **ErrImagePull vs ImagePullBackOff?** First failure vs the waiting state after repeated failures.
- **Private registry?** `imagePullSecrets` on the pod/ServiceAccount; on EKS node role or IRSA with `ecr:GetAuthorizationToken`.
- **Why did `kind load` matter locally?** Nodes have no access to your Mac's Docker images; the tag must exist inside the node.
- **`latest` tag?** Mutable and with `IfNotPresent` nodes may run different content; banks ban it.
- **How to stop a bad tag reaching prod?** Admission policy (Kyverno/Gatekeeper) + CI check + digest pinning.
