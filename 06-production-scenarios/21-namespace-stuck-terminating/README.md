# Scenario 21: Namespace stuck in `Terminating`

> **Tools.** Open source: kubectl, `kubectl-tree`, Argo CD/Flux (their finalizers are a classic cause), operators' finalizers. Banks: restricted RBAC (only platform team deletes namespaces), change tickets for namespace deletion, GitOps with sync-wave cleanup. Interview line: "A finalizer is a promise that something will clean up; Terminating forever means nobody keeps the promise."
> **Local vs EKS.** Same. Typical EKS causes: a deleted CRD/controller (e.g. cert-manager, Argo CD, ALB controller) left objects with finalizers, or an unavailable APIService (metrics, webhook) breaks discovery.

## 1. What users saw
Nothing for running apps; the platform team could not recreate or clean the namespace, and a pipeline that `delete namespace` + recreate hung.

## 2. How to break it (done in a throw-away namespace, never `bank`)
```bash
kubectl create ns stuck-demo
kubectl -n stuck-demo create configmap protected --from-literal=a=b
kubectl -n stuck-demo patch configmap protected --type=merge -p '{"metadata":{"finalizers":["example.com/cleanup-controller"]}}'
kubectl delete ns stuck-demo --wait=false
```

## 3. Investigate
```bash
kubectl get ns stuck-demo                              # Terminating (stays)
kubectl get ns stuck-demo -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}{"\n"}{end}'
#  NamespaceContentRemaining=True  Some resources are remaining: configmaps. has 1 resource instances
#  NamespaceFinalizersRemaining=True  ... example.com/cleanup-controller in 1 resource instances
kubectl api-resources --verbs=list --namespaced -o name | xargs -n1 kubectl get -n stuck-demo --ignore-not-found -o name
#  configmap/protected         <- what is left (CRDs included)
kubectl -n stuck-demo get configmap protected -o jsonpath='{.metadata.deletionTimestamp} {.metadata.finalizers}'
kubectl get apiservice | grep -v True                  # a broken APIService also blocks discovery (NamespaceDeletionDiscoveryFailure)
```
The conditions on the namespace tell you exactly what blocks it (content remaining, finalizers, discovery failure).

## 4. Root cause
Namespace deletion waits for all objects to be gone. One ConfigMap had a finalizer owned by a controller that does not exist (or is down), so the object has a `deletionTimestamp` but is never removed, and the namespace stays Terminating.

## 5. Fix (in order)
1. Find the owner of the finalizer and fix/restore that controller so it can finish cleanup (best, because the cleanup may matter: cloud load balancers, DNS, volumes).
2. If the owner is gone for good, remove the finalizer on the object: `kubectl -n stuck-demo patch configmap protected --type=merge -p '{"metadata":{"finalizers":null}}'` (done: namespace disappeared in seconds).
3. If the discovery check fails, repair/delete the broken `APIService` first.
4. Last resort only: patch the namespace's `/finalize` subresource with an empty finalizer list; this can orphan cloud resources.
Never use #4 on a production namespace without the platform owner's approval.

## 6. Prevention
- Uninstall in order: delete custom resources **before** deleting their CRD/controller; Helm uninstall of operators last.
- RBAC: only the platform team can delete namespaces; protect production namespaces with admission policy (deny delete without an annotation/approval).
- Monitor namespaces in Terminating > 10 min; document finalizer owners; use GitOps pruning order.
- Keep `bank` out of delete scripts; delete the Helm release (`helm uninstall`) instead of the namespace.

## 7. 30-second answer
"A namespace stays Terminating while objects with finalizers remain or API discovery is broken. `kubectl get ns -o yaml` conditions say which: here NamespaceFinalizersRemaining named the finalizer, and listing resources found one ConfigMap. I first try to restore the controller that owns the finalizer so cleanup runs; if it is gone for good, I remove the finalizer on that object. Patching the namespace finalize endpoint is the last resort because it can orphan cloud resources."

## 8. Commands to show
`kubectl get ns`, `kubectl get ns -o jsonpath conditions`, `kubectl api-resources --verbs=list --namespaced | xargs kubectl get`, `kubectl patch ... finalizers:null`, `kubectl get apiservice`.

## 9. Follow-up questions
- **What is a finalizer?** A key in `metadata.finalizers` that blocks actual deletion until its controller removes it (e.g. PVC protection, service LoadBalancer cleanup).
- **Why not `--force --grace-period=0`?** Doesn't skip finalizers; it only affects pods and can break guarantees.
- **CRD stuck deleting?** Instances with finalizers and no controller: same fix.
- **What does deleting a namespace delete?** Everything in it (PVCs, Secrets). In prod prefer `helm uninstall`.
- **PVC stuck Terminating?** `kubernetes.io/pvc-protection` finalizer while a pod still uses it.
