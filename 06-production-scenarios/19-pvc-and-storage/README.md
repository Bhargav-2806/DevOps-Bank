# Scenario 19: Storage problems (volume pinned to a node, PVC stuck Pending)

> **Tools.** Open source: local-path-provisioner (KIND), Rook/Ceph, Longhorn, Velero (backup), CloudNativePG. Banks: **RDS** (no PVCs for the DB), EBS CSI gp3 with snapshots and KMS encryption for stateful add-ons, AWS Backup. Interview line: "An EBS volume lives in one AZ and attaches to one node, so a pod with a volume is pinned just like our local-path volume."
> **Local vs EKS.** Local-path PV has `nodeAffinity` to one node. On EKS an EBS PV is pinned to one **AZ**; a pod can only move to a node in that AZ, so a drain with no capacity in that AZ leaves it Pending (`volume node affinity conflict`).

## Part A. Draining the node that holds the database volume
### 1. What users saw
**An outage.** During the drain 40 of 45 requests returned **502** (the UI was still served), until the node was uncordoned. Postgres data was safe.
### 2. How to break it
```bash
kubectl drain $(kubectl -n bank get pod postgres-0 -o jsonpath='{.spec.nodeName}') --ignore-daemonsets --delete-emptydir-data
```
### 3. Investigate
```bash
kubectl -n bank get pods | grep postgres               # postgres-0  0/1 Pending
kubectl -n bank describe pod postgres-0 | sed -n '/Events/,$p'
#  FailedScheduling: 0/3 nodes are available: 1 node(s) didn't match PersistentVolume's node affinity,
#                    1 node(s) had untolerated taint(s), 1 node(s) were unschedulable.
kubectl get pv -o jsonpath='{.items[*].spec.nodeAffinity}'      # required: kubernetes.io/hostname In [bank-prod-worker2]
kubectl -n bank get pvc,sts                              # PVC Bound (fine), sts 0/1
kubectl -n bank get endpointslice -l kubernetes.io/service-name=accounts-api   # API pods NotReady (DB down)
```
### 4. Root cause
The `local-path` volume only exists on one node. The StatefulSet pod can only run there; when that node is cordoned/drained it has nowhere to go, so the DB (and therefore the API) stays down.
### 5. Fix
`kubectl uncordon <node>`: postgres-0 started, the API recovered, and the count query returned the same 4 rows. (Never `delete pvc` to "unstick": that destroys the data.)
### 6. Prevention
RDS Multi-AZ for the database; for stateful workloads on EKS use replicas across AZs (operators like CloudNativePG), `WaitForFirstConsumer` storage classes, node capacity in every AZ, PDB + maintenance windows, backups (snapshots/Velero) with tested restores. Do the DB node last in a maintenance rotation, with the app in a maintenance mode.

## Part B. PVC stuck Pending (bad StorageClass)
```bash
kubectl create ns scratch   # PVC with storageClassName: gp3-encrypted (does not exist) + a pod using it
```
Observed: `pvc/data-test Pending`; PVC event `ProvisioningFailed: storageclass.storage.k8s.io "gp3-encrypted" not found`; pod event `FailedScheduling: pod has unbound immediate PersistentVolumeClaims`; `kubectl get sc` shows only `standard (default)`.
Investigate: `kubectl get pvc`, `kubectl describe pvc`, `kubectl get sc`, `kubectl get pv`, provisioner pods. Fix: use an existing StorageClass (or create the class); a PVC's `storageClassName` is immutable, so delete and recreate the (empty) PVC. Common causes on EKS: EBS CSI driver add-on not installed or no IRSA permissions, wrong AZ, quota, `WaitForFirstConsumer` waiting for a pod.

## 7. 30-second answer
"A pod with a local or EBS volume is pinned to where its volume lives. When we drained the node holding Postgres the pod went Pending with 'volume node affinity conflict', the API lost its DB and users got 502s until uncordon; data stayed safe in the PVC. A PVC stuck in Pending is almost always a missing StorageClass or provisioner problem; `describe pvc` events say which. In a bank the DB is RDS Multi-AZ, and any stateful app has replicas across zones plus tested backups."

## 8. Commands to show
`kubectl describe pod/pvc`, `kubectl get pv,pvc,sc`, `kubectl get pv -o jsonpath` (nodeAffinity), `kubectl drain/uncordon`, `kubectl get events`.

## 9. Follow-up questions
- **PVC Bound but pod Pending?** Node affinity/AZ of the volume vs available nodes/taints/cordon.
- **Retain vs Delete reclaim policy?** Delete removes the volume with the PVC (dangerous for prod); Retain keeps it.
- **volumeBindingMode WaitForFirstConsumer?** Delays binding until the pod is scheduled so the volume is created in the right zone.
- **Can you move a PV between AZs?** Not directly: snapshot and restore into a new volume in the other AZ.
- **StatefulSet scale/ordering?** Stable names and PVC per replica (`data-postgres-0`); PVCs are not deleted when the StatefulSet is deleted.
