# Scenario 12: NetworkPolicy blocking traffic (deny-by-default gone wrong)

> **Tools.** Open source: Calico, Cilium (Hubble flow logs), kube-network-policies (kindnet). Banks: Calico Enterprise / Isovalent for policy visibility and compliance evidence; on EKS the VPC CNI network policy engine. Interview line: "Default-deny is the goal; the cost is that every missing rule is a silent timeout."
> **Local vs EKS.** EKS VPC CNI enforces policies only if network policy is enabled on the add-on (or Calico/Cilium installed); security groups for pods are a second layer.

## 1. What users saw
Mostly nothing for the pods already running (existing connections are allowed to continue). A **restarted** API pod never became Ready, so capacity quietly dropped to 1 pod.

## 2. How to break it
Someone deletes the allow rule and the API pod restarts:
```bash
kubectl -n bank delete netpol allow-api-to-postgres
kubectl -n bank delete pod <one accounts-api pod>
```

## 3. Investigate
```bash
kubectl -n bank get pods -l app=accounts-api           # new pod 0/1 Running
kubectl -n bank logs <new-pod> | grep -i "Failed to obtain JDBC Connection"     # a TIMEOUT, not "Connection refused"
kubectl -n bank exec <new-pod> -- timeout 4 bash -c 'echo > /dev/tcp/postgres/5432'   # hangs/fails: packets are silently dropped
kubectl -n bank get netpol                             # allow-api-to-postgres missing; default-deny-all present
kubectl -n bank describe netpol default-deny-all
kubectl -n bank get pods --show-labels                 # do selectors match the pod labels?
```
Tell-tale: **timeout = policy/firewall drop**, **connection refused = nothing listening** (a reset comes back), **no route/DNS error = other issue**.

## 4. Root cause
`default-deny-all` blocks all ingress and egress. The only rule that allowed API to reach Postgres was deleted, so new connections from the API to port 5432 are dropped silently. Old pooled connections survived (conntrack), which hid the problem until a pod restarted.

## 5. Fix
Restore the rule through Helm (the chart owns it): `helm upgrade ... --atomic --wait` recreated `allow-api-to-postgres` (Helm 4 server-side apply recreates deleted objects; Helm 3 may not). Pod became Ready.

## 6. Prevention
- Policies live in the chart/Git, changed only by release; RBAC so people can't delete NetworkPolicies by hand; audit log alert on NetworkPolicy deletes.
- Tests after every release: a connectivity smoke test (API -> DB, ingress -> API) and a negative test (UI -> DB must fail).
- Flow logs (Hubble/Calico) to see drops; document the traffic matrix.
- Always include DNS egress rule (scenario 11).

## 7. 30-second answer
"With default-deny, a missing allow rule shows up as timeouts, not errors. Running pods kept working on established connections, but a new API pod couldn't reach Postgres and stayed NotReady. I confirmed with a TCP test from the pod, saw the allow rule was gone, and restored it by re-running the Helm release. Prevention is policy as code in Helm, restricted RBAC, and connectivity tests after each deploy."

## 8. Commands to show
`kubectl get netpol`, `kubectl describe netpol`, `kubectl exec ... /dev/tcp test`, `kubectl get pods --show-labels`, `kubectl logs`, `helm upgrade`.

## 9. Follow-up questions
- **Does the policy apply to established connections?** Typically not (stateful); new connections are blocked.
- **Is a NetworkPolicy namespaced?** Yes; selectors use podSelector/namespaceSelector (the `kubernetes.io/metadata.name` label).
- **Egress and DNS?** If you deny egress you must allow port 53.
- **Does kubelet probe traffic need a rule?** No: node-originated traffic is allowed by CNI implementations (here the probes worked).
- **How to debug without tools?** Compare labels vs selectors, test with a debug pod, check CNI logs; use Hubble/Calico flow logs when available.
