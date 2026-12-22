# EKS Scenario 05: ImagePullBackOff from ECR (auth, network, architecture)

> **NOT RUN: no AWS access. Outputs below are illustrative.**
> **Tools.** Open source: Harbor, Trivy, crane/skopeo. Banks: ECR (or Artifactory) with scan on push, pull-through cache, VPC endpoints. Interview line: "On EKS the question is never just 'is the tag right': it is tag, permission, network path and CPU architecture."
> **Local vs EKS.** KIND scenario 05 was a wrong tag. On EKS there are three more causes. See [../../04-ecr-images.md](../../04-ecr-images.md).

## 1. What users saw
A release to `1.1.0` stalled: new `accounts-api` pods `ImagePullBackOff`, `helm upgrade --atomic` failed after 5 minutes and rolled back. Users saw no outage (old pods kept serving) but the release did not ship.

## 2. How to break it (AWS)
```bash
# a) tag that doesn't exist
helm upgrade devops-bank 03-helm/devops-bank -n bank -f 03-helm/devops-bank/values-prod.yaml -f 07-eks/code/values-eks-prod.yaml --set api.image.tag=9.9.9 --atomic --wait
# b) detach AmazonEC2ContainerRegistryReadOnly from the node role (or a repo policy that denies the node role)
aws iam detach-role-policy --role-name KarpenterNodeRole-bank-prod --policy-arn arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly
# c) private subnets, no NAT and no ecr/s3 VPC endpoints   d) push an arm64-only image to amd64 nodes
```

## 3. Investigate (illustrative)
```bash
kubectl -n bank get pods
# accounts-api-5c8d...  0/1  ImagePullBackOff  0  3m
kubectl -n bank describe pod accounts-api-5c8d...      # read the Events message, it names the cause
```
| Event message | Cause |
|---|---|
| `...:9.9.9: not found` | tag does not exist (a) |
| `failed to authorize: ... 401 Unauthorized` / `no basic auth credentials` | node role lacks ECR pull permission, or cross-account repo policy (b) |
| `dial tcp ...:443: i/o timeout` / `failed to resolve reference ... timeout` | no network path: NAT/VPC endpoints/SG (c) |
| Pod starts then `exec format error` (CrashLoop, not pull error) | image architecture != node architecture (d) |
```bash
aws ecr describe-images --repository-name devops-bank/accounts-api --query 'imageDetails[].imageTags'
aws ecr get-login-password --region ap-south-1 >/dev/null && echo "creds ok"       # from a node/bastion
aws iam list-attached-role-policies --role-name KarpenterNodeRole-bank-prod
aws ec2 describe-vpc-endpoints --query 'VpcEndpoints[].ServiceName'                  # ecr.api, ecr.dkr, s3 present?
kubectl debug node/<node> -it --image=busybox -- nslookup 111122223333.dkr.ecr.ap-south-1.amazonaws.com
docker buildx imagetools inspect 111122223333.dkr.ecr.ap-south-1.amazonaws.com/devops-bank/accounts-api:1.1.0   # platforms
```

## 4. Root cause (per variant)
a) wrong tag; b) node role missing ECR read permission or a deny in repo policy/SCP; c) nodes could not reach ECR API/registry/S3 layers; d) image built on an Apple Silicon Mac for arm64 only.

## 5. Fix
a) Correct the tag, `helm upgrade`. b) Re-attach the managed policy / fix the repository policy (cross-account allow for the node role) in Terraform; new pulls work at once (credentials are refreshed by the kubelet). c) Add `ecr.api`, `ecr.dkr` interface endpoints and the S3 gateway endpoint (and allow 443 in the endpoint SG). d) Rebuild with `docker buildx build --platform linux/amd64,linux/arm64 --push`.

## 6. Prevention
- CI pushes immutable, multi-arch tags, the pipeline verifies the tag exists before `helm upgrade`.
- Node role permissions and VPC endpoints are in the Terraform base module; pre-prod pull test.
- `--atomic --wait` (already in `deploy-prod.sh`) so a bad pull never replaces a healthy release.
- ECR scan + pull-through cache; alert on `ImagePullBackOff` count.
- Deploy by digest.

## 7. Interview: 30-second answer
"I read the pod event: 'not found' is a tag, 401 is authorization, a timeout is network, and `exec format error` is architecture. On EKS the node role pulls from ECR, so I check its ECR permission and the repository policy, then the path: NAT or the ECR and S3 VPC endpoints. Because we deploy with `--atomic`, the old pods kept serving and Helm rolled back; I fixed the cause in Terraform and re-ran the upgrade."

## 8. Interview: commands to show
`kubectl describe pod`, `aws ecr describe-images`, `aws ecr get-login-password`, `aws iam list-attached-role-policies`, `aws ec2 describe-vpc-endpoints`, `docker buildx imagetools inspect`.

## 9. Interview: likely follow-ups
- **Do I need imagePullSecrets for ECR?** Not in the same account: the node role is used. Needed for external registries.
- **Why does S3 matter for ECR?** Layers are served from S3; without the endpoint, pulls hang after auth.
- **Auth token lifetime?** 12 hours; the kubelet credential provider refreshes it.
- **Pods on Fargate?** Use the pod execution role instead of the node role.
- **How to avoid Docker Hub limits?** ECR pull-through cache.
