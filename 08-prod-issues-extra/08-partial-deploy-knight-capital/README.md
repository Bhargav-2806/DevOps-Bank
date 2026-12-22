# Extra 08: A deployment reaches only some servers and old code wakes up (Knight Capital, 2012)

> **Source (real incident, finance).** SEC press release: [Knight Capital, Oct 2013](https://www.sec.gov/news/press-release/2013-222) (settlement). Narrative: [The Register](https://www.theregister.com/2013/10/23/lone_sysadmin_caused_462_meeellion_wall_street_crash/), [SiliconANGLE](https://siliconangle.com/2013/10/25/how-poor-devops-culture-lead-to-a-465m-trading-loss-for-knight-capital/). The "8 servers, 1 missed" detail is from these retellings, not the SEC page.
> **Tools.** Open source: Helm `--atomic`, Argo Rollouts / Flagger (canary), feature-flag tools (Unleash, OpenFeature). Banks: Helm with `--atomic`, change windows, canary + auto-rollback, **kill switch**, dual approval. Interview line: "Same artifact everywhere, verified after deploy, and a way to stop it in seconds."
> **Local vs EKS.** Our rule "Helm only, `--atomic --wait`, `helm history`" is exactly the control missing here. Pair with [06 scenario 09](../../06-production-scenarios/09-bad-configmap-failed-rollout) and [15](../../06-production-scenarios/15-helm-pending-upgrade).

## 1. What users saw
On **1 August 2012** Knight's automated router sent **over 4 million orders in 45 minutes** to fill just 212 customer orders, trading 397 million shares. Loss **more than $460 million**; the firm nearly collapsed. SEC penalty: **$12 million**, plus an independent controls consultant.

## 2. How it happened
- New code was deployed in July 2012, but (per the retellings) it was **copied manually to only 7 of 8 servers**; no one verified the rollout.
- The one old server still contained a long-dead function ("Power Peg") whose flag was **reused** by the new feature, so the old code woke up and started trading.
- **97 automated emails** warned before the open; nobody acted on them (SEC order).
- No kill switch and no cap that stopped orders when exposure exceeded limits; incident procedures were not written down.

## 3. Investigate (the Kubernetes version of "what is running where")
```bash
helm history devops-bank -n bank
kubectl -n bank get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.containers[*].image}{"\n"}{end}'
kubectl -n bank get deploy -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.template.spec.containers[0].image}{"\n"}{end}'
kubectl -n bank rollout status deploy/accounts-api
# any pod on an old ReplicaSet?
kubectl -n bank get rs -l app=accounts-api
```

## 4. Root cause
Manual, unverified, partial deployment + a repurposed flag + dead code left in the codebase + no automated stop. Process failure, not a single typo.

## 5. Fix (and how a bank-grade pipeline avoids it)
Immediate: stop the system (kill switch / scale to 0), roll back everything to one known version. Afterwards: deploy only by pipeline, one immutable image digest, verify the version on **every** replica.

## 6. Prevention
- One deploy path: `helm upgrade --atomic --wait` from CI; nobody copies files to servers.
- Pin by **image digest**, not a movable tag; compare running digests against the release record.
- Canary (1 pod, 5%) with automatic rollback on error rate (Argo Rollouts/Flagger).
- Never reuse an old flag name; delete dead code; feature flags with owners.
- Business-level circuit breakers: max order rate, max exposure, kill switch the on-call can use in seconds.
- Alerts that **page**, not email.

## 7. Interview: 30-second answer
"Knight Capital lost over $460 million in 45 minutes in 2012 after a manual deployment missed one of eight servers, which woke up old code. The fix is process: one pipeline, Helm with `--atomic --wait`, immutable image digests, a canary with auto-rollback, alerts that page, and a kill switch. In my own project every prod change goes through `helm upgrade --atomic` and `helm history`, so partial and unreviewed changes can't happen."

## 8. Interview: commands to show
```bash
helm upgrade devops-bank 03-helm/devops-bank -n bank -f values-prod.yaml --atomic --wait --timeout 5m
helm history devops-bank -n bank; helm rollback devops-bank <rev> -n bank --wait
kubectl -n bank get pods -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[0].image,IMAGEID:.status.containerStatuses[0].imageID
```

## 9. Likely follow-ups
- **Why digests?** A tag like `1.4` can be re-pushed; a digest identifies exact bytes, so "all pods run the same thing" is provable.
- **What's a kill switch in K8s?** A feature flag or `kubectl scale --replicas=0` runbook, plus NetworkPolicy deny; for trading/payments also an upstream limit (rate limit at the gateway).
- **Isn't this just old finance?** Same pattern as a partial `helm upgrade` or a half-finished DB migration; the controls are the same.
