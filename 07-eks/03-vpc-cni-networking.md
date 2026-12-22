# 03. Networking on EKS: VPC CNI, pod IPs, network policy

> **Status: theory + code. Nothing run on AWS. Outputs illustrative.**
> **Tools.** Open source: Calico, Cilium (also replaces kube-proxy). Banks: **AWS VPC CNI** (supported by AWS) with its network policy; Calico Enterprise / Isovalent Enterprise when they need more (L7, FQDN rules, flow logs). Interview line: "VPC CNI gives pods real VPC IPs, so security groups and flow logs just work, but IPs are a finite resource I must plan."
> **Local vs EKS.** KIND uses kindnet with a virtual pod network (10.244.x). On EKS each pod gets a **real IP from your VPC subnet**.

## How VPC CNI works (simple)
- Every EC2 node has ENIs (network cards). Each ENI has several secondary private IPs.
- The `aws-node` DaemonSet (VPC CNI) keeps a **warm pool** of those IPs and gives one to each pod.
- So **max pods per node** = `ENIs * (IPs per ENI - 1) + 2`, limited by instance type. Example `m5.large`: 3 * (10-1) + 2 = **29 pods**. `t3.small`: 11 pods.
- Pod IP is a VPC IP: reachable from other VPC resources (RDS, other VPCs through peering) with no NAT, and visible in VPC Flow Logs.

## The classic problem: IP exhaustion (scenario 01)
Pods draw IPs from the **node's subnets**. A `/24` subnet = about 250 IPs. Add warm-pool IPs held for future pods and a busy cluster runs out: pods stuck `ContainerCreating` with `failed to assign an IP address to container`.

Fixes, from cheapest to biggest:
1. **Bigger subnets** (we use /19 in [terraform/main.tf](code/terraform/main.tf): 8,190 IPs each). Plan at design time: it cannot be resized later.
2. **Prefix delegation** (`ENABLE_PREFIX_DELEGATION=true`): ENIs hand out /28 blocks (16 IPs) instead of single IPs. Higher max pods per node and fewer API calls, but needs subnets with contiguous free /28 blocks (fragmentation hurts).
3. **Tune warm pool**: `WARM_IP_TARGET`, `MINIMUM_IP_TARGET`, `WARM_ENI_TARGET` to stop each node hoarding spare IPs.
4. **Custom networking**: pods use a **secondary CIDR** (e.g. `100.64.0.0/16`) via `ENIConfig`, keeping the main subnets for nodes/LBs/RDS.
5. **IPv6 cluster** (long term; pods get IPv6 and the IP shortage ends).

## Network policy on VPC CNI
- Since VPC CNI 1.14+ it enforces Kubernetes `NetworkPolicy` itself (eBPF), turned on with `enableNetworkPolicy: "true"` in the add-on config (already in [eksctl-bank-prod.yaml](code/eksctl-bank-prod.yaml)). **The chart's policies (`networkPolicy.enabled: true`) work as they are** (default-deny, allow ui->api, api->db, DNS, ingress controller).
- Without that setting, policies are created but **silently not enforced**. Check with `aws-node` logs / a test pod.
- Pod-level firewall beyond that: **Security Groups for Pods** (assign an SG to a pod, e.g. only the API pod may reach RDS on 5432). Needs supported instance types and `ENABLE_POD_ENI=true`.

## RDS and security groups (the part that bites)
Node SG, cluster SG, RDS SG: the RDS SG must allow 5432 from the **node/pod SG** (or the pod's own SG with Security Groups for Pods). On KIND this is just a Service name `postgres`; on EKS an NLB-less DB connection can time out because of an SG, not because of Kubernetes. Compare with scenario 10.

## Code
Add-on config (from the eksctl/Terraform files): `{"enableNetworkPolicy":"true","env":{"ENABLE_PREFIX_DELEGATION":"true","WARM_PREFIX_TARGET":"1"}}`
```bash
# ILLUSTRATIVE
kubectl -n kube-system get ds aws-node
kubectl -n kube-system get ds aws-node -o jsonpath='{.spec.template.spec.containers[0].env}' | jq
kubectl get node ip-10-20-3-41... -o jsonpath='{.status.allocatable.pods}'      # 110 with prefix delegation, 29 without (m5.large)
aws ec2 describe-subnets --filters Name=tag:Name,Values=bank-prod-private* \
  --query 'Subnets[].{az:AvailabilityZone,free:AvailableIpAddressCount}'
```

## How to explain in an interview
**30-second answer.** "VPC CNI assigns real VPC IPs to pods from ENIs on the node, so max pods per node depends on instance type and the subnet size is a hard ceiling. In a bank I size pod subnets generously, enable prefix delegation, watch free IPs per subnet, and can add a secondary CIDR with custom networking. It also enforces NetworkPolicy natively when enabled, so our default-deny policies work unchanged."

**Commands to show.** `kubectl get ds aws-node -n kube-system`, `kubectl describe node | grep -A2 Allocatable`, `aws ec2 describe-subnets` (free IPs), `kubectl logs -n kube-system ds/aws-node | grep -i "ipamd"`.

**Likely follow-ups**
- *Max pods formula?* `ENIs * (IPs per ENI - 1) + 2`. With prefix delegation: `ENIs * (IPs per ENI - 1) * 16 + 2` capped (110 or 250 by kubelet recommendation).
- *Why does a new node join but pods fail with IP errors?* Subnet exhausted, or ENI limit reached, or no IAM permission for the CNI (needs `AmazonEKS_CNI_Policy`).
- *Overlay vs VPC CNI?* Overlay (Calico VXLAN, Cilium tunnel) saves IPs but adds encapsulation, hides pod IPs from VPC tools. VPC CNI: native speed, SG integration, but IP planning.
- *NetworkPolicy not enforced?* `enableNetworkPolicy` not on; or old CNI version; or node image kernel too old for eBPF.
- *How do pods reach the internet in private subnets?* Via NAT Gateway (one per AZ) or VPC endpoints for AWS services (ECR, S3, STS, Secrets Manager) to avoid NAT cost and keep traffic private.
