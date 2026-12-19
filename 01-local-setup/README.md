# 01-local-setup: Local "Production" cluster on KIND

## Install once (Mac)
```bash
brew install kind kubectl helm
# Docker Desktop -> Settings -> Resources: Memory 5 GB, CPUs 4
```

## Create the Prod cluster
```bash
kind create cluster --config 01-local-setup/kind-bank-prod.yaml
kubectl config use-context kind-bank-prod
kubectl get nodes -o wide        # expect 1 control-plane + 2 workers, all Ready
```

## Only one cluster
We run **only `bank-prod`**. QA exists only as `values-qa.yaml` in the Helm chart, to show how environments differ. It is never deployed.

## Pause and resume (saves RAM and battery)
```bash
docker stop bank-prod-control-plane bank-prod-worker bank-prod-worker2
docker start bank-prod-control-plane bank-prod-worker bank-prod-worker2
```

## Next phase
Done: see 04-ingress and 03-helm.
