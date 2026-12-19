# Scenario 13: Ingress errors (404, 502, 504)

> **Tools.** Open source: F5 NGINX IC (OSS), Traefik, HAProxy; Blackbox exporter for probes. Banks: F5 BIG-IP / NGINX Plus with WAF, or AWS ALB/NLB with WAF and Shield; synthetic monitoring. Interview line: "The status code points at a layer: 404 = routing, 502 = bad upstream, 503/504 = no capacity or timeout."
> **Local vs EKS.** On EKS the NLB/ALB adds its own codes and health checks; check the target group health too.

## 1. What users saw
Each variant below, observed on bank-prod through `http://localhost`.

## 2. How to break it and what we saw
| Break | Command | Result |
|---|---|---|
| **404** wrong host / path | `curl -H "Host: evil.example" localhost/api/info` | **404** (the Ingress only matches host `localhost`) |
| **502** no endpoints | `kubectl -n bank patch svc accounts-api --type=json -p '[{"op":"replace","path":"/spec/selector/app","value":"accounts-apii"}]'` (also `kubectl scale deploy accounts-api --replicas=0`) | **502 Bad Gateway** from nginx |
| **Hang -> 504/502** wrong Service `targetPort` | `kubectl -n bank patch svc accounts-api --type=json -p '[{"op":"replace","path":"/spec/ports/0/targetPort","value":9999}]'` | No answer for 80 s; controller log: `upstream timed out (110: Connection timed out) while connecting` |
Restore: patch the value back (`"http"` / `accounts-api`) or `helm upgrade`.

## 3. Investigate
```bash
curl -i localhost/api/info                               # status + "Server: nginx"
kubectl -n bank get ingress devops-bank; kubectl -n bank describe ingress devops-bank   # rules, backends, Events (Rejected?)
kubectl -n bank get svc,endpointslice                    # does the Service have endpoints? right port?
kubectl -n bank get pods -l app=accounts-api -o wide     # Ready? labels match the Service selector?
kubectl -n nginx-ingress logs deploy/nginx-ic-nginx-ingress-controller --tail=30   # upstream errors with IP:port
kubectl -n bank exec deploy/netbanking-ui -- wget -qO- -T3 http://accounts-api:8080/api/info   # test the Service from inside
```
Decision tree: 404 -> host/path/ingressClass; 502 -> endpoints empty or backend resets; 503/504 -> overloaded / no ready pods / timeouts; no response -> NetworkPolicy or wrong port.

## 4. Root cause (per variant)
- 404: request didn't match any Ingress rule (host, path, or wrong `ingressClassName`; also an Ingress **Rejected** by F5 IC, seen in this project when host was empty).
- 502: the Service had no ready endpoints (selector typo, scaled to 0, or all pods NotReady).
- Hang: the Service pointed to port 9999 where nothing listens; **and** the NetworkPolicy only allows 8080, so packets are dropped silently and the connection times out instead of being refused.

## 5. Fix
Correct the Service selector/port (or let `helm upgrade` reapply), scale the Deployment back, then re-test with curl. Check the controller log shows 200s again.

## 6. Prevention
- Keep Service selector/ports in the chart; a post-deploy smoke test through the ingress (`curl /api/info`, check status and version).
- Readiness probes so only healthy pods are endpoints; PDB/HPA for capacity.
- Alert on ingress 5xx rate and on empty endpoints (`kube_endpoint_address_available == 0`).
- Timeouts: set `nginx.org/proxy-connect-timeout` and `proxy-read-timeout` deliberately (F5 uses `nginx.org/*` annotations, not `nginx.ingress.kubernetes.io/*`).

## 7. 30-second answer
"I read the status code as a layer: 404 means no Ingress rule matched, 502 means the controller reached a Service with no usable backend, 504 or a hang means connect/read timeouts. I check the Ingress events first, then the Service endpoints and selectors, then controller logs, and test the Service from inside the cluster. We reproduced 404 with a wrong Host, 502 with a bad selector, and a hang with a wrong targetPort that the NetworkPolicy silently dropped."

## 8. Commands to show
`curl -i`, `kubectl describe ingress`, `kubectl get svc,endpointslice`, `kubectl logs` (ingress controller), `kubectl exec ... wget service`.

## 9. Follow-up questions
- **502 vs 503 vs 504?** 502 bad upstream/no backend, 503 service unavailable (some controllers use it for no endpoints), 504 upstream timeout. Varies by controller: F5 NGINX returned 502 for empty endpoints here.
- **Service has endpoints but 502?** Backend closes connections, wrong protocol (HTTP vs HTTPS), wrong port, keep-alive mismatch.
- **Ingress works with curl to pod but not through Service?** Selector/targetPort mismatch.
- **Where do TLS errors show?** At the controller/LB; `525`-like errors come from CDNs, not Kubernetes.
- **ALB on EKS?** Target group unhealthy -> 503; check health check path/port and security groups.
