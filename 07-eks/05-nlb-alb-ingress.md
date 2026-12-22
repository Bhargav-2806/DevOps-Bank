# 05. Traffic into EKS: NLB in front of F5 NGINX IC (or ALB)

> **Status: theory + code. Nothing run on AWS. Outputs illustrative.**
> **Tools.** Open source: F5 NGINX IC (OSS), Traefik, HAProxy, Envoy Gateway. Banks: **AWS NLB/ALB + WAF + Shield** at the edge, F5 BIG-IP / NGINX Plus where F5 is already the standard. Interview line: "ALB is a smart L7 AWS service (WAF, OIDC), NLB is a fast L4 pipe. We use NLB + our own NGINX IC when we need NGINX features and one ingress layer that behaves the same on KIND and EKS."
> **Local vs EKS.** KIND: NGINX IC `hostPort` 80/443 mapped to the Mac. EKS: no hostPort; a **Service of type LoadBalancer** creates an AWS load balancer that sends traffic to the controller pods.

## Two designs
**A) NLB -> F5 NGINX IC -> Services (our choice).**
```
Internet/VPN -> (WAF / CloudFront) -> NLB (TLS, 443) -> NGINX IC pods (3, one per AZ) -> ClusterIP Services -> pods
```
Same Ingress objects and `nginx.org/*` annotations as KIND. Chart `ingress.yaml` is unchanged except `host`. Only 1 load balancer for all apps.

**B) ALB per Ingress (AWS Load Balancer Controller).**
```
Internet -> ALB (WAF, TLS, OIDC) -> pod IPs (target-type ip) -> pods
```
No NGINX layer. More AWS-native, less to run, but Ingress annotations become `alb.ingress.kubernetes.io/*`, each Ingress group creates an ALB (cost), and routing features are ALB's.

| | NLB + NGINX IC | ALB (LBC) |
|---|---|---|
| Layer | L4 then L7 in cluster | L7 AWS-managed |
| WAF | Put WAF in front (CloudFront/ALB) | Native `wafv2-acl-arn` |
| TLS | ACM on NLB or in NGINX | ACM on ALB |
| Rate limit, rewrites, canary | NGINX features (`nginx.org/*`, VirtualServer) | Limited |
| Same on KIND | Yes | No |
| You patch | the controller (F5 releases) | nothing (AWS-managed LB) |

## The AWS Load Balancer Controller (LBC)
Runs in the cluster, watches `Service type=LoadBalancer` (NLB) and `Ingress class alb`, and creates AWS load balancers, target groups and security-group rules. Needs:
1. **IAM role** (IRSA/Pod Identity) with the official LBC policy.
2. **Subnet tags**: `kubernetes.io/role/elb=1` (public), `kubernetes.io/role/internal-elb=1` (private) so it finds subnets. Missing tags = LB never created.
3. Install: `helm install aws-load-balancer-controller eks/aws-load-balancer-controller -n kube-system --set clusterName=bank-prod --set serviceAccount.name=aws-load-balancer-controller`.

## Target type: `ip` vs `instance`
- `ip`: LB targets **pod IPs** directly (possible because of VPC CNI). Fewer hops, health checks go to the pod, works with ClusterIP services. **Use this.**
- `instance`: LB targets node NodePorts. Needs NodePort services (bank rule: **no NodePort**), extra hop via kube-proxy.

## Health checks: the #1 source of "unhealthy targets"
- NLB (TCP check on traffic port) marks a target healthy when the NGINX port accepts connections. ALB marks healthy only on the **HTTP code** you allow (`200` default) from `healthcheck-path`.
- Security group: node/pod SG must allow the LB's SG/subnet CIDR on the target port (LBC can manage this: `aws-load-balancer-manage-backend-security-group-rules`).
- During a rollout: pod gets terminated, LB still sends traffic until **deregistration delay** ends. Mitigate with the **pod readiness gate** (LBC injects it when namespace has `elbv2.k8s.aws/pod-readiness-gate-inject=enabled`), `preStop` sleep and `terminationGracePeriodSeconds`. This is our scenario 18 in the AWS world.

## Code
- [code/values-eks-nginx-ic.yaml](code/values-eks-nginx-ic.yaml): NGINX IC chart values with `service.type: LoadBalancer` + NLB annotations (compare with `04-ingress/values-nginx-ic.yaml`).
- [code/alb-ingress-alternative.yaml](code/alb-ingress-alternative.yaml): same routing through an ALB.
```bash
# ILLUSTRATIVE
helm upgrade --install nginx-ic nginx-stable/nginx-ingress -n nginx-ingress --create-namespace \
  --version 2.9.2 -f 04-ingress/values-nginx-ic.yaml -f 07-eks/code/values-eks-nginx-ic.yaml
kubectl -n nginx-ingress get svc
# NAME                         TYPE           EXTERNAL-IP                                                      PORT(S)
# nginx-ic-nginx-ingress-...   LoadBalancer   k8s-nginxing-nginxic-0a1b2c3d4e-5f6a7b8c9d.elb.ap-south-1.amazonaws.com   80:..,443:..
aws elbv2 describe-target-health --target-group-arn <arn>
# Target Id 10.20.3.77:80  Port 80  State: healthy
```
DNS: Route 53 alias record `netbanking.hdfc.example` -> the NLB. Client IP: NLB with `preserve_client_ip` or Proxy Protocol v2 (then enable `proxy-protocol` in the NGINX ConfigMap, or you will get garbage/400 errors).

## How to explain in an interview
**30-second answer.** "On EKS we put an NLB in front of the F5 NGINX Ingress Controller: the AWS Load Balancer Controller creates the NLB from the Service annotations, using IP targets so traffic goes straight to controller pods in three AZs. TLS ends at the NLB with an ACM cert, WAF sits in front, and the same Ingress and `nginx.org` annotations from KIND work unchanged. If we needed native WAF/OIDC per app, we would use an ALB through the same controller."

**Commands to show.** `kubectl -n nginx-ingress get svc,pods -o wide`, `kubectl describe svc` (events show the LBC creating the LB), `aws elbv2 describe-load-balancers / describe-target-health`, `kubectl -n kube-system logs deploy/aws-load-balancer-controller`.

**Likely follow-ups**
- *NLB or ALB?* Above table. NLB: static IPs, PrivateLink, low latency, non-HTTP, keep your own NGINX. ALB: WAF, OIDC, host/path rules AWS-side.
- *Why not NodePort?* Extra hop, wide open port range on every node, unclear health; `ip` mode skips it.
- *Why LB shows "unhealthy" but pod is fine?* SG blocks LB, wrong health check path/port/code, readiness fails, target-type mismatch. Scenario 03.
- *How do you do zero-downtime deploys behind NLB?* readiness gates, `preStop` sleep, PDB, deregistration delay (60s).
- *Where is TLS terminated?* At NLB (ACM) for simplicity; or pass-through to NGINX if the bank wants end-to-end TLS (cert-manager + NGINX); say the trade-off: pass-through = no L7 on the LB, certs in cluster.
- *Does the F5 IC need a licence?* OSS edition: no. NGINX Plus adds JWT, active health checks, dashboard and support.
