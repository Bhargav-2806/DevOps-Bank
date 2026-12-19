# Scenario 11: DNS failure (CoreDNS down)

> **Tools.** Open source: CoreDNS, NodeLocal DNSCache, dnsutils/netshoot debug pods. Banks: same CoreDNS with NodeLocal cache + monitoring on DNS latency/errors (Dynatrace/Prometheus). Interview line: "It's always DNS; check CoreDNS before blaming the app."
> **Local vs EKS.** EKS runs CoreDNS as a managed add-on (2 replicas). Common prod issues: too few replicas, `ndots:5` query amplification, conntrack/ENI limits (about 1024 packets/s per ENI to the VPC resolver), NetworkPolicy blocking UDP/TCP 53.

## 1. What users saw
At first nothing: running pods kept pooled DB connections and served 200. The failure shows when a pod **starts or reconnects**: a restarted API pod stays NotReady.

## 2. How to break it
```bash
kubectl -n kube-system scale deploy coredns --replicas=0
kubectl -n bank delete pod <one accounts-api pod>        # forces a new pod to resolve "postgres"
```

## 3. Investigate
```bash
kubectl -n kube-system get pods -l k8s-app=kube-dns       # none
kubectl -n bank exec <ui-pod> -- nslookup postgres        # ";; connection timed out; no servers could be reached"
kubectl -n bank exec <api-pod> -- getent hosts postgres   # exit code 2 (not found)
kubectl -n bank get pods -l app=accounts-api              # new pod 0/1
kubectl -n bank logs <new-pod> | grep -i -E "UnknownHost|Connection"
kubectl -n bank exec <pod> -- cat /etc/resolv.conf        # nameserver 10.96.0.10 (kube-dns ClusterIP), search bank.svc.cluster.local ...
kubectl -n kube-system get svc kube-dns; kubectl -n kube-system get endpointslice -l kubernetes.io/service-name=kube-dns
```
"no servers could be reached" (timeout) = nobody answers on port 53. "NXDOMAIN" would mean DNS works but the name is wrong.

## 4. Root cause
CoreDNS had zero replicas, so the `kube-dns` Service has no endpoints and every lookup times out. Already-open connections survive; anything new that needs a name (new pod, reconnect, new outbound call) fails.

## 5. Fix
```bash
kubectl -n kube-system scale deploy coredns --replicas=2
kubectl -n kube-system rollout status deploy/coredns
```
The NotReady API pod became Ready by itself, and the app was fine again (200/200).

## 6. Prevention
- 2+ CoreDNS replicas with anti-affinity across nodes/AZs, PDB, autoscaling proportional to cluster size; NodeLocal DNSCache.
- Alert on CoreDNS errors/latency (`coredns_dns_responses_total`, `coredns_dns_request_duration_seconds`).
- NetworkPolicies always allow DNS egress (see `allow-dns-egress` in the chart). Use FQDN + trailing dot or lower `ndots` for external names to cut queries.
- Retry/backoff in clients; don't cache failures forever.

## 7. 30-second answer
"Symptoms: pods can't reach services by name, but IPs work. I test from inside a pod with nslookup or getent, then check `kube-dns` endpoints and the CoreDNS pods. Here CoreDNS was scaled to zero: running pods survived on existing connections, but a restarted API pod couldn't resolve `postgres` and stayed NotReady until I scaled CoreDNS back. In prod we run multiple CoreDNS replicas spread across zones, NodeLocal cache, and alerts on DNS errors."

## 8. Commands to show
`kubectl get pods -n kube-system -l k8s-app=kube-dns`, `kubectl exec ... nslookup`, `cat /etc/resolv.conf`, `kubectl get endpointslice (kube-dns)`, `kubectl logs -n kube-system -l k8s-app=kube-dns`.

## 9. Follow-up questions
- **Timeout vs NXDOMAIN?** Timeout = DNS unreachable/down; NXDOMAIN = name doesn't exist.
- **What is ndots:5?** Names with fewer than 5 dots are tried with search suffixes first, multiplying queries; use FQDNs for external hosts.
- **Intermittent DNS failures?** Overloaded CoreDNS, conntrack race (UDP), NodeLocal DNSCache, ENI packet limits on EKS.
- **Does a NetworkPolicy affect DNS?** Yes, deny-by-default egress must allow UDP/TCP 53 to kube-dns.
- **Why did running pods survive?** Established TCP connections need no new lookups; JVM also caches DNS for a short TTL.
