# Extra 07: Critical CVE in the ingress controller's admission webhook (IngressNightmare, CVE-2025-1974)

> **Source (real incident).** Kubernetes blog: [Ingress-nginx CVE-2025-1974: What you need to know](https://kubernetes.io/blog/2025/03/24/ingress-nginx-cve-2025-1974/); Wiz research: [IngressNightmare](https://wiz.io/blog/ingress-nginx-kubernetes-vulnerabilities). Fixed versions per the Kubernetes blog: **1.12.1 and 1.11.5**.
> **Tools.** Open source: community `ingress-nginx` (now retired, see PROJECT_GOAL), F5 NGINX IC, Gateway API controllers, Trivy operator. Banks: supported controller or AWS ALB/NLB, vulnerability SLAs (critical = days), SBOM for every image. Interview line: "Anything exposed to the internet and running with cluster-wide secret access needs an owner and a patch SLA."
> **Local vs EKS.** This project already moved to the F5 NGINX IC because ingress-nginx was retired. The risk pattern (an admission webhook reachable inside the cluster) applies to *any* webhook.

## 1. What users saw
Nothing, until patched or exploited. Wiz rated it **9.8 critical, unauthenticated remote code execution**. The controller pod usually can read **all Secrets in the cluster**, so one bug could mean cluster takeover. The Kubernetes blog says over 40% of administrators were using ingress-nginx.

## 2. How it works (simply)
The controller has an **admission webhook**: Kubernetes asks it "is this new Ingress valid?" by sending the object over the network. The webhook builds an NGINX config and tests it. A crafted Ingress could inject config that loads attacker code. The webhook port was reachable from **any pod** in the cluster network (in many setups even without authentication), so a single compromised pod could attack the controller.

## 3. Investigate (what you would run)
```bash
kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{" "}{range .spec.containers[*]}{.image}{" "}{end}{"\n"}{end}' | grep -i ingress-nginx
helm list -A | grep -i ingress
kubectl get validatingwebhookconfigurations
kubectl get networkpolicy -A | grep -i admission
kubectl auth can-i get secrets --as=system:serviceaccount:ingress-nginx:ingress-nginx -A
```

## 4. Root cause
An input-validation flaw in a component that had **too much power** (cluster-wide secret read) and **too much reachability** (webhook open to every pod).

## 5. Fix
Upgrade to a patched controller (1.12.1 / 1.11.5 or later). Until then, per the advisories: turn the admission webhook off (`controller.admissionWebhooks.enabled=false` in the Helm chart), then re-enable after upgrading.

## 6. Prevention
- Default-deny NetworkPolicy; only the API server may call the webhook port.
- Narrow the controller's RBAC (namespace-scoped secrets where possible).
- Image scanning in CI and in-cluster; patch SLA for criticals; subscribe to the project's security advisories.
- Don't run unmaintained components: the community project was later retired, which is why this repo uses F5 NGINX IC.
- Keep the Ingress controller in its own namespace with Pod Security `restricted`.

## 7. Interview: 30-second answer
"IngressNightmare was a critical RCE in the ingress-nginx admission webhook: any pod could send it a crafted Ingress, and the controller can read cluster Secrets, so it meant cluster takeover. Fix: upgrade to 1.12.1 or 1.11.5, or disable the webhook as a stop-gap. Prevention: NetworkPolicy so only the API server reaches the webhook, least-privilege RBAC, scanning and a patch SLA, and not running unmaintained controllers, which is why we use F5 NGINX IC."

## 8. Interview: commands to show
```bash
helm upgrade ingress-nginx ingress-nginx/ingress-nginx -n ingress-nginx --reuse-values --version <fixed>   # historical fix
helm upgrade <rel> <chart> -n <ns> --reuse-values --set controller.admissionWebhooks.enabled=false          # stop-gap
kubectl -n ingress-nginx get netpol
trivy image <controller-image> --severity CRITICAL
```

## 9. Likely follow-ups
- **Why is a webhook dangerous?** The API server trusts it and it handles untrusted YAML; if it's reachable from pods it is an attack surface inside the cluster.
- **Is disabling the webhook safe?** Yes for availability, but you lose early config validation: a bad Ingress can break NGINX reload, so only do it short-term.
- **How do you find out about such CVEs?** Vendor advisories, the Kubernetes security-announce list, Trivy/Grype scans on a schedule, and an inventory of every image in prod.
