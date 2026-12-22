# EKS Scenario 01: VPC CNI IP exhaustion (pods stuck ContainerCreating)

> **NOT RUN: no AWS access. Every output below is illustrative, written from how EKS behaves. Confirm on a real cluster later.**
> **Tools.** Open source: Calico/Cilium overlay (no VPC IP use), `kubectl-view-allocations`. Banks: AWS VPC CNI with prefix delegation + subnet-IP alarms in CloudWatch; sometimes IPv6. Interview line: "With VPC CNI the subnet is your pod capacity, so IP planning is capacity planning."
> **Local vs EKS.** On KIND pod IPs come from a big virtual range and can never run out in practice. On EKS they come from your subnets. See [../../03-vpc-cni-networking.md](../../03-vpc-cni-networking.md).

## 1. What users saw
Month-end salary day: HPA scaled `accounts-api` from 2 to 4 pods during peak, then a node-group scale-out added nodes. New pods stayed `ContainerCreating`; some API calls got 502/503 because capacity never grew.

## 2. How to break it (AWS)
Use a small pod subnet (e.g. three `/26` subnets, about 60 IPs each) and scale a test Deployment to more pods than free IPs:
```bash
kubectl -n bank scale deploy accounts-api --replicas=80      # more than the free IPs in the node subnets
```
Same effect in real life: a long-lived `/24` subnet shared with RDS/NLB ENIs, warm-pool IPs held by each node.

## 3. Investigate (illustrative output)
```bash
kubectl -n bank get pods
# accounts-api-7d9c...   0/1   ContainerCreating   0   6m
kubectl -n bank describe pod accounts-api-7d9c...
# Warning FailedCreatePodSandBox  kubelet  Failed to create pod sandbox: rpc error: code = Unknown desc = failed to setup network
#   for sandbox "...": plugin type="aws-cni" name="aws-cni" failed (add): add cmd: failed to assign an IP address to container
kubectl -n kube-system logs ds/aws-node -c aws-node | grep -i -E "no available IP|InsufficientFreeAddressesInSubnet"
# "failed to allocate a private IP/Prefix address: InsufficientFreeAddressesInSubnet: The specified subnet does not have enough free addresses"
aws ec2 describe-subnets --subnet-ids subnet-0abc... --query 'Subnets[].{az:AvailabilityZone,free:AvailableIpAddressCount}'
# [{"az":"ap-south-1a","free":0}]
kubectl get node <n> -o jsonpath='{.status.allocatable.pods}{"\n"}'     # 29 (m5.large, no prefix delegation)
kubectl get pods -A -o wide --field-selector spec.nodeName=<n> | wc -l   # node is at its pod limit too
```
Two different ceilings: **per-node** (ENI limit, node says `Too many pods`) and **per-subnet** (no free IPs).

## 4. Root cause
Pod IPs come from the node's subnet. The subnet had no free addresses (or the node hit its ENI/IP limit), so the CNI plugin could not give the pod an IP and the sandbox never started. The pod is healthy; the network is not.

## 5. Fix
- **Immediate:** scale down non-critical workloads, delete unused ENIs/orphans, add nodes in a subnet that still has IPs (or another AZ).
- **Short term:** add a **secondary CIDR** (e.g. `100.64.0.0/16`) to the VPC, create new pod subnets, enable **custom networking** (`AWS_VPC_K8S_CNI_CUSTOM_NETWORK_CFG=true`, `ENIConfig` per AZ), roll the nodes.
- **Per node limit:** enable **prefix delegation** (`ENABLE_PREFIX_DELEGATION=true`), roll nodes (max pods 110).
- Reduce hoarding: `WARM_IP_TARGET=2` / `MINIMUM_IP_TARGET`.

## 6. Prevention
- Design: `/19` or larger private subnets for pods, separate from NLB/RDS subnets; capacity math in the design doc: `pods needed x 1.3 < free IPs`.
- CloudWatch alarm on `AvailableIpAddressCount` per subnet (and VPC IPAM / `aws-vpc-cni` metrics).
- Prefix delegation from day 1; pod count in capacity reviews; test scale-out peak in non-prod.
- Karpenter `limits` and HPA `maxReplicas` sized with the IP budget.

## 7. Interview: 30-second answer
"Pods were stuck ContainerCreating with `failed to assign an IP address`. On EKS the VPC CNI hands out real subnet IPs, so I checked `aws-node` logs and the subnet's free-IP count: it was zero, plus nodes were near their ENI pod limit. Short term I freed IPs and moved nodes to a subnet with room; the permanent fix is a secondary CIDR with custom networking and prefix delegation, and an alarm on free IPs per subnet. In design I size pod subnets as /19."

## 8. Interview: commands to show
`kubectl describe pod` (FailedCreatePodSandBox), `kubectl -n kube-system logs ds/aws-node`, `aws ec2 describe-subnets` (free IPs), `kubectl get node -o jsonpath='{.status.allocatable.pods}'`, `kubectl get ds aws-node -n kube-system -o yaml | grep -A1 PREFIX`.

## 9. Interview: likely follow-ups
- **Max pods on m5.large?** 29 without prefix delegation; 110 with.
- **Why not just a bigger subnet?** Subnet CIDR cannot be resized; add secondary CIDR/new subnets.
- **Does prefix delegation fix everything?** It raises per-node pods and cuts API calls, but needs free contiguous /28 blocks; a fragmented subnet can still fail.
- **Will the pods recover by themselves?** Yes, once IPs free up the kubelet retries; nothing is wrong in the pod.
- **How is this different from Pending?** `Pending` = scheduler problem (scenario 06); `ContainerCreating` + sandbox error = node/CNI problem.
- **Alternative CNI?** Cilium/Calico overlay avoids VPC IP use but loses SG-for-pods and native VPC visibility.
