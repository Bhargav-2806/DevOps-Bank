# EKS Scenario 03: NLB / ALB shows unhealthy targets (users get 502/503 or timeouts)

> **NOT RUN: no AWS access. Outputs below are illustrative.**
> **Tools.** Open source: NGINX/HAProxy/Envoy, Blackbox exporter. Banks: AWS NLB/ALB + WAF/Shield, synthetic monitoring, VPC Flow Logs. Interview line: "Walk the path hop by hop: DNS, LB listener, target group health, security group, pod readiness, then the app."
> **Local vs EKS.** KIND has no load balancer: scenario 13 covers the in-cluster layer (404/502/504). On EKS add the AWS layer in front. See [../../05-nlb-alb-ingress.md](../../05-nlb-alb-ingress.md).

## 1. What users saw
`https://netbanking.hdfc.example` hangs, or returns **503 Service Temporarily Unavailable** (ALB with no healthy targets) or connection timeouts (NLB). Inside the cluster everything looks fine: pods `Running`, `kubectl port-forward` works.

## 2. How to break it (AWS)
Pick one:
```bash
# a) security group: remove the rule that lets the NLB/ALB reach the target port
aws ec2 revoke-security-group-ingress --group-id sg-node --protocol tcp --port 80 --source-group sg-lb
# b) ALB health check path wrong
kubectl -n bank annotate ingress devops-bank-alb alb.ingress.kubernetes.io/healthcheck-path=/nope --overwrite
# c) target-type: instance with ClusterIP service  (LBC cannot create the target group / targets)
# d) subnets missing kubernetes.io/role/elb tag -> the Service stays <pending> and no LB is created
```

## 3. Investigate (illustrative)
```bash
kubectl -n nginx-ingress get svc                     # EXTERNAL-IP <pending>?  -> LBC problem, subnet tags, IAM
kubectl -n nginx-ingress describe svc nginx-ic-nginx-ingress-controller    # Events: SuccessfullyReconciled / FailedBuildModel (no subnets)
kubectl -n kube-system logs deploy/aws-load-balancer-controller | tail      # "couldn't auto-discover subnets", "AccessDenied elasticloadbalancing:..."
aws elbv2 describe-target-health --target-group-arn <arn>
# Target 10.20.3.77:80  State: unhealthy  Reason: Target.FailedHealthChecks  Description: Health checks failed with these codes: [404]
# or: Target.Timeout  ("Request timed out")  ->  security group / NetworkPolicy
kubectl -n nginx-ingress get pods -o wide            # do the pod IPs match the registered targets?
kubectl -n nginx-ingress exec deploy/<x> -- wget -qO- localhost:80   # app answering?
aws ec2 describe-security-groups --group-ids sg-node --query 'SecurityGroups[].IpPermissions'
```
Reading the **Reason**:
| Reason | Meaning | Check |
|---|---|---|
| `Target.Timeout` | Packets dropped | SG/NACL, NetworkPolicy, wrong port |
| `Target.FailedHealthChecks` + code 404/301/500 | Reached it, wrong answer | health check path/port/matcher, host-based Ingress needs Host header |
| `Target.NotRegistered` / `Target.NotInUse` | No target / AZ not enabled | LBC logs, cross-zone, subnets |
| `Elb.InitialHealthChecking` | Still starting | wait / interval settings |

## 4. Root cause (per variant)
a) node/pod SG did not allow the LB on the target port (timeout); b) health check path returned 404, so the target was drained and the LB had zero healthy targets; c) wrong target-type for the Service type; d) subnet tags/IAM missing so the controller never built the LB.

## 5. Fix
Fix it where the cause is: add the SG rule (or let LBC manage SG rules), set the right `healthcheck-path`/`port`/`success-codes`, use `target-type: ip`, add the subnet tags, fix the LBC IAM role. Watch targets turn `healthy`; re-test with `curl -i https://...`.

## 6. Prevention
- LBC manages backend SG rules; tag subnets in Terraform; an LB + target-health alarm (`UnHealthyHostCount`, `HealthyHostCount < 2`).
- ALB health check path = the app's readiness endpoint (`/actuator/health/readiness` for `accounts-api`), NLB TCP check on the controller port.
- Pod readiness gates + `preStop` sleep + PDB so rollouts never deregister every target.
- Smoke test after every deploy through the real hostname.
- NetworkPolicy must allow from the controller/LB source CIDR to the pods (our chart allows from the ingress namespace; with IP targets the NLB source is the VPC subnet CIDR: check).

## 7. Interview: 30-second answer
"I follow the path: Route 53, load balancer listener, target group, security group, pod. `describe-target-health` gives a reason code: Timeout means packets are dropped, so I check the security group and NetworkPolicy; FailedHealthChecks with a 404 means the health check path or Host header is wrong. If the Service has no external address, the AWS Load Balancer Controller logs show missing subnet tags or IAM. I fix it in Terraform/Helm and confirm targets go healthy."

## 8. Interview: commands to show
`kubectl get svc,ingress`, `kubectl describe svc`, LBC logs, `aws elbv2 describe-target-health`, `aws ec2 describe-security-groups`, `curl -vk https://host`.

## 9. Interview: likely follow-ups
- **NLB vs ALB health checks?** NLB: TCP/HTTP on the target port, healthy if connection (TCP) succeeds. ALB: HTTP with matcher.
- **Everything healthy but 504?** ALB idle timeout (60s default) vs slow backend, or app timeout; tune idle timeout and proxy timeouts.
- **Zero-downtime deploys?** Readiness gates, deregistration delay, `preStop` sleep.
- **Client IP lost?** NLB `preserve_client_ip`, or Proxy Protocol v2 with NGINX `proxy-protocol` enabled (mismatch gives 400s).
- **Where does the NetworkPolicy matter?** With target-type `ip` the LB talks straight to pods: the policy must allow that source.
