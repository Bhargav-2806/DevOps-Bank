# Extra 11: Container breakout through the container runtime (runc "Leaky Vessels", CVE-2024-21626)

> **Source (real vulnerability, Jan 2024).** [Palo Alto Unit 42 / Prisma Cloud](https://www.paloaltonetworks.com/blog/prisma-cloud/leaky-vessels-vulnerabilities-container-escape/); [NVD CVE-2024-21626](https://nvd.nist.gov/vuln/detail/CVE-2024-21626); [oss-security advisory](https://openwall.com/lists/oss-security/2024/01/31/6). Affected: **runc up to 1.1.11; fixed in 1.1.12**.
> **Tools.** Open source: gVisor, Kata Containers, Falco, Trivy. Banks: patched node AMIs (Bottlerocket / EKS-optimised), **Fargate or Kata** for untrusted workloads, Pod Security `restricted`, runtime detection (GuardDuty EKS Runtime Monitoring). Interview line: "Containers share the host kernel; the runtime patch level is part of our security boundary."
> **Local vs EKS.** On EKS the runtime comes with the **node AMI**, so patching = rolling nodes to a newer AMI (same pipeline as extra 01).

## 1. What users saw
Nothing. It was a vulnerability, not an outage. Risk: a malicious image or a user who can run containers could get **read/write access to the host filesystem**, then take the node, and from there other tenants' secrets.

## 2. How it works (simply)
runc leaked an open **file descriptor** that points at a directory on the host. If a container's working directory (`process.cwd`) is set to that descriptor's path (e.g. `/proc/self/fd/7`), the container process starts **inside the host's filesystem**. Docker `build` and `run`, and Kubernetes pods using runc, were all affected.

## 3. Investigate
```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,RUNTIME:.status.nodeInfo.containerRuntimeVersion,KERNEL:.status.nodeInfo.kernelVersion
# on node (SSM): runc --version     # must be >= 1.1.12
aws eks describe-nodegroup --cluster-name bank-prod --nodegroup-name ng1 --query nodegroup.releaseVersion
# images with suspicious workdir:
docker inspect <img> --format '{{.Config.WorkingDir}}'      # look for /proc/self/fd/*
```

## 4. Root cause
A bug in a low-level component that every container depends on. No amount of app hardening helps if the runtime is vulnerable and you allow untrusted images.

## 5. Fix
Roll nodes to an AMI with runc 1.1.12 or newer (managed node group update, Karpenter drift replacement), update Docker Desktop/CI build hosts, rebuild nothing else. Check node patch level via inventory.

## 6. Prevention
- Run only images from our ECR, scanned and signed; block unknown workdirs by admission policy where practical.
- Pod Security `restricted`, no privileged pods, seccomp `RuntimeDefault`, drop capabilities (already in this repo's chart).
- Regular node AMI refresh (e.g. monthly) and an emergency path for critical runtime CVEs.
- Sandboxing (Fargate, Kata, gVisor) for third-party code; runtime detection (Falco/GuardDuty).
- Separate build hosts from prod; builds run in ephemeral isolated runners.

## 7. Interview: 30-second answer
"Leaky Vessels (CVE-2024-21626) was a runc file-descriptor leak: a crafted image could set its working directory to the leaked descriptor and land in the host filesystem, i.e. container escape. Fix is runc 1.1.12, which on EKS means rolling the nodes to a newer AMI. Our layers: only scanned images from our ECR, restricted Pod Security with seccomp and dropped capabilities, regular AMI refresh, and runtime detection."

## 8. Interview: commands to show
```bash
kubectl get nodes -o wide
kubectl get pod -n bank -o jsonpath='{.items[0].spec.securityContext}{"\n"}{.items[0].spec.containers[0].securityContext}'
aws eks update-nodegroup-version --cluster-name bank-prod --nodegroup-name ng1
trivy image --severity HIGH,CRITICAL <ecr>/accounts-api:<tag>
```

## 9. Likely follow-ups
- **Does Pod Security restricted stop this?** It reduces damage but the bug is in the runtime before your app runs; patching is the real fix.
- **Containers vs VMs?** Containers share the kernel, so isolation is weaker; for hostile multi-tenancy use microVMs (Firecracker/Fargate, Kata).
- **How do you know all nodes are patched?** Inventory of runtime version per node (query above) and an AMI-age alert.
