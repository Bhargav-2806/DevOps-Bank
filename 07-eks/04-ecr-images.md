# 04. Images on EKS: ECR, scanning, pull permissions

> **Status: theory + code. Nothing run on AWS. Outputs illustrative.**
> **Tools.** Open source: Harbor, Trivy, Cosign. Banks: **ECR** (AWS-native) or JFrog Artifactory (many banks), scanned by Inspector / Prisma Cloud / Aqua, signed images. Interview line: "Prod pulls only from our private registry, immutable tags, scanned and (ideally) signed. Never `latest`, never Docker Hub directly."
> **Local vs EKS.** KIND: `docker build` + `kind load docker-image devops-bank/accounts-api:1.0.0`, `pullPolicy: IfNotPresent`. EKS: build in CI, push to ECR, nodes pull over the network.

## Flow
```
CI build -> trivy/Inspector scan -> push to ECR (immutable tag, KMS encrypted) -> helm upgrade with the new tag -> node pulls
```
```bash
# ILLUSTRATIVE
aws ecr create-repository --repository-name devops-bank/accounts-api --region ap-south-1 \
  --image-tag-mutability IMMUTABLE \
  --image-scanning-configuration scanOnPush=true \
  --encryption-configuration encryptionType=KMS
aws ecr put-lifecycle-policy --repository-name devops-bank/accounts-api --lifecycle-policy-text file://code/ecr-lifecycle-policy.json

aws ecr get-login-password --region ap-south-1 | docker login --username AWS --password-stdin 111122223333.dkr.ecr.ap-south-1.amazonaws.com
docker buildx build --platform linux/amd64 -t 111122223333.dkr.ecr.ap-south-1.amazonaws.com/devops-bank/accounts-api:1.0.0 --push 02-app/accounts-api
```
**Apple Silicon gotcha:** your Mac builds `arm64`. EKS nodes in the example are `amd64` (`m6i`). Build multi-arch (`--platform linux/amd64,linux/arm64`) or the pod fails with `exec format error`. (Graviton nodes are arm64 and about 20% cheaper.)

## How nodes get permission to pull
- The **node IAM role** needs `AmazonEC2ContainerRegistryReadOnly` (or the newer `...PullOnly`). Managed node groups and Karpenter's node role include it. The kubelet's credential provider fetches a token (valid 12 hours) for you: **no imagePullSecrets needed** inside the same account/region.
- **Cross-account** ECR (shared registry account): repository policy must allow the other account's node role.
- **Private subnets without NAT**: add VPC endpoints `ecr.api`, `ecr.dkr` (interface) and `s3` (gateway; layers are stored in S3). Missing S3 endpoint = pull hangs even though auth works.
- **Pull-through cache** for public images (Docker Hub, quay): bank pulls via ECR, scanned and cached, avoiding Docker Hub rate limits and unreviewed images.

## Mapping to the chart
`values-eks-prod.yaml` swaps `devops-bank/accounts-api` for the ECR URL; the app image tag drives `APP_VERSION` as it does on KIND. Deploy by **digest** (`repository@sha256:...`) for full immutability. `pullPolicy: IfNotPresent` with immutable tags is safe and faster.

## Image security checklist (bank)
Non-root user (already: nginx-unprivileged, Spring app non-root), distroless/slim base, scan on push + continuous (Inspector re-scans when new CVEs appear), fail the pipeline on Critical, sign with Cosign and verify with an admission policy (Kyverno / Sigstore policy controller), SBOM stored.

## How to explain in an interview
**30-second answer.** "Images live in private ECR with immutable tags, KMS encryption, scan on push and a lifecycle policy. Nodes pull using the node role's ECR read permission, so no pull secrets. In private subnets I need ECR and S3 VPC endpoints. We deploy a specific tag or digest through Helm, never `latest`. Public base images come through an ECR pull-through cache."

**Commands to show.** `aws ecr describe-images`, `aws ecr describe-image-scan-findings`, `kubectl describe pod` (Events: Pulling/Failed), `aws ecr get-login-password`, `kubectl get pod -o jsonpath='{.status.containerStatuses[0].imageID}'` (the digest actually running).

**Likely follow-ups**
- *ImagePullBackOff on EKS: causes?* Wrong tag/repo, no ECR permission on node role, no network path (NAT/endpoints), cross-account policy, wrong architecture. See scenario 05 (EKS-ECR).
- *Why immutable tags?* A tag always means the same bits: audit and rollback are reliable.
- *Pull secrets?* Only for external registries. ECR in the same account needs none.
- *Scan results: what blocks a release?* Critical/High with a fix available, per bank policy; exceptions need risk acceptance.
- *ECR vs Artifactory?* ECR: native IAM, no servers. Artifactory: one tool for all artifact types, on-prem or multi-cloud, existing at many banks.
