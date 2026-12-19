# 04-ingress: F5 NGINX Ingress Controller (OSS) on bank-prod

Chart `nginx-stable/nginx-ingress` 2.9.2 = controller 5.8.2 (Apache 2.0). Installed by `./install.sh` (also installs metrics-server).

## How traffic flows (Mac -> pod)
```
http://localhost  ->  KIND extraPortMappings (80/443)  ->  control-plane node  ->  hostPort on the NGINX IC pod
   ->  Ingress rules:  /api -> Service accounts-api:8080 (ClusterIP)   /  -> Service netbanking-ui:8080 (ClusterIP)
```
No NodePort anywhere. The controller's own Service is ClusterIP too.

## Decisions (and why)
| Decision | Why |
|---|---|
| `nginx-ingress` namespace = Pod Security `privileged` | hostPort is not allowed by baseline/restricted. One namespace is relaxed on purpose. The `bank` namespace stays `restricted`. |
| Controller pinned to the `ingress-ready` node + control-plane toleration | That node is the one KIND maps ports 80/443 on |
| `enableSnippets: false` | Raw nginx config in Ingress objects is a known privilege-escalation path |
| Ingress needs a `host` | F5 IC rejects rules without one: `spec.rules[0].host: Required value` (we hit this for real) |
| Config via `nginx.org/*` annotations | `nginx.ingress.kubernetes.io/*` (retired community controller) are silently ignored |
| Images loaded with `docker save --platform linux/arm64` + `kind load image-archive` | `kind load docker-image` fails on Docker Desktop's containerd image store (`content digest ... not found`) |

## Tools: open source vs bank
- Open source: F5 NGINX IC (OSS), Traefik, HAProxy, Contour. The community `ingress-nginx` was retired in March 2026.
- Banks: F5 NGINX Plus / BIG-IP, NetScaler, Kong Enterprise (support SLA, WAF), or AWS ALB / NLB.
- Interview line: "Same Ingress API, different controller: the YAML is portable, the annotations are not."

## Local -> EKS
hostPort + KIND mapping becomes an **NLB** in front of the controller (Service type LoadBalancer with NLB annotations), or AWS Load Balancer Controller (ALB). TLS terminates at the NLB/ALB (ACM cert) or at the controller. metrics-server loses `--kubelet-insecure-tls`.

## Interview: how to explain this
**30 seconds:** "All app Services are ClusterIP, so nothing is reachable directly. One NGINX ingress controller is the only door in: it routes `/` to the UI and `/api` to the API. I chose the F5 NGINX controller because the community ingress-nginx was retired in March 2026 and a bank can't run an unpatched internet-facing component. On EKS an NLB sits in front of it."

**Commands to show**
```bash
kubectl get pods,svc -n nginx-ingress
kubectl get ingressclass
kubectl -n bank get ingress devops-bank
kubectl -n bank describe ingress devops-bank          # events show Rejected/accepted
kubectl -n nginx-ingress logs deploy/nginx-ic-nginx-ingress-controller --tail=20
curl -i http://localhost/api/info
```

**Likely follow-ups**
- *Why not NodePort?* Opens a port on every node, no L7 routing/TLS/WAF, hard to audit.
- *Ingress vs Service type LoadBalancer?* One LB + host/path routing for many services vs one cloud LB per service (cost, sprawl).
- *Ingress returns 404?* No matching host/path, or the Ingress was Rejected (check `describe ingress` events and controller logs).
- *502/503?* 503 = no ready endpoints behind the Service; 502 = backend closed the connection/crashed.
- *Where does TLS end on EKS?* ACM cert on the NLB/ALB, or cert-manager + Secret on the controller. Bank rule: TLS 1.2+.
