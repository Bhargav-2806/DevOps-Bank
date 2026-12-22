# Extra 03: Service-discovery failure turns into a full bank outage (Monzo, October 2017)

> **Source (real incident, a bank).** InfoQ: [Monzo Outage Post Mortem](https://www.infoq.com/news/2017/11/Monzo-Outage-Post-Mortem); The Register: [Kubernetes bug, Monzo](https://www.theregister.com/2017/10/31/kubernetes_bug_bank_app_monzo/); Monzo's own KubeCon talk: [Anatomy of a Production Kubernetes Outage](https://speakerdeck.com/obeattie/anatomy-of-a-production-kubernetes-outage-kubecon-eu-2018). Only facts from the InfoQ page are stated as fact.
> **Tools.** Open source: Linkerd, Istio, Envoy, CoreDNS. Banks: managed mesh/App Mesh or plain Services + internal NLB; fewer moving parts. Interview line: "Every layer you add (mesh, proxy) is another thing that can fail the whole platform."
> **Local vs EKS.** Our `bank-prod` has no mesh. Pair with [06 scenario 11 (DNS)](../../06-production-scenarios/11-dns-failure) and [10 (DB down)](../../06-production-scenarios/10-db-down).

## 1. What users saw
Card payments and current-account payments failed. The company runs hundreds of microservices on Kubernetes in AWS, and for a time the whole payments platform was affected.

## 2. How it happened
1. A Kubernetes cluster change was made about **a week before** the outage; a **Kubernetes bug caused requests to time out** afterwards.
2. Because of the timeouts, the service proxy (**linkerd**) stopped receiving updates about where services were. Traffic went to stale addresses, one service failed.
3. Engineers **restarted all linkerd instances** to fix it. This exposed a **version incompatibility** between the Kubernetes and linkerd versions, so linkerd could not start properly. A single-service problem became a **platform-wide** outage.

## 3. Investigate (what you would run in a similar case)
```bash
kubectl get endpoints <svc> -n bank                    # are endpoints up to date?
kubectl get pods -o wide | grep <svc>                  # do pod IPs match what clients call?
kubectl -n kube-system logs deploy/<proxy-or-coredns> --tail=100
kubectl get --raw /readyz?verbose                      # API server health
kubectl get events -A --sort-by=.lastTimestamp | tail -30
```

## 4. Root cause
Two latent problems stacked: a Kubernetes bug that only showed itself a week after a change, and an untested **mass restart** of a critical component whose version did not match the cluster. The "fix" caused the bigger outage.

## 5. Fix
Roll back the proxy/component to a compatible version, bring services up in dependency order, then fix the version skew properly. Improve alerts at each layer.

## 6. Prevention
- **Never restart every instance of a shared component at once.** Do one, check, then the rest (this is what `maxUnavailable: 1` and canaries are for).
- Version compatibility matrix in the repo; upgrade on a staging cluster that mimics prod.
- Alerts and dashboards for each layer (API server latency, proxy errors, endpoint count) so a slow leak is visible during the week before.
- Keep a **degraded mode**: critical payment path should not depend on a fragile discovery layer.

## 7. Interview: 30-second answer
"A real bank example: Monzo in 2017. A Kubernetes bug made API calls time out, so their linkerd proxies stopped getting service updates. When they restarted all the proxies at once, a version incompatibility stopped them from coming back, and it became a platform outage. The lesson is: change a shared component one instance at a time, check version compatibility, and have alerts on every layer, not just the app."

## 8. Interview: commands to show
```bash
kubectl rollout restart deploy/<proxy> -n <ns>      # then watch, and pause if it goes wrong:
kubectl rollout pause deploy/<proxy> -n <ns>
kubectl rollout status deploy/<proxy> -n <ns>
kubectl get pdb -A
kubectl get endpointslices -n bank
```

## 9. Likely follow-ups
- **Why not restart everything quickly?** Because if the new state is broken you lose the working replicas too. Rolling with `maxUnavailable: 1` and readiness gates keeps some capacity.
- **Do you need a mesh in a bank?** Only if you need mTLS and traffic policy at scale; otherwise plain Services plus NetworkPolicy are simpler and have fewer failure modes.
- **How is this different from our DNS scenario?** There the resolver failed; here discovery data was stale, a quieter failure that restarts cannot fix.
