# EKS Scenario 06: Pod Pending, "volume node affinity conflict" (EBS and AZs)

> **NOT RUN: no AWS access. Outputs below are illustrative.**
> **Tools.** Open source: Longhorn, Rook-Ceph, Velero. Banks: EBS CSI gp3 for pods, **RDS Multi-AZ for databases**, EFS for shared files, AWS Backup. Interview line: "An EBS volume lives in one AZ and attaches to one node: stateful pods are pinned to that AZ."
> **Local vs EKS.** KIND scenario 19 showed the same message with a local-path volume pinned to a node. On EKS the pin is an **Availability Zone**. See [../../06-storage-ebs-csi.md](../../06-storage-ebs-csi.md).

## 1. What users saw
After a node was replaced during maintenance, the Postgres StatefulSet pod (the dev/stand-in database) stayed `Pending`. `/api` returned 502 (same symptom as scenario 10), UI still 200.

## 2. How to break it (AWS)
```bash
# StorageClass with Immediate binding and no AZ spread: PV is created in a random AZ (say ap-south-1a)
# then cordon/drain everything in 1a, or force the pod to 1b:
kubectl -n bank patch statefulset postgres --type=json -p '[{"op":"add","path":"/spec/template/spec/nodeSelector","value":{"topology.kubernetes.io/zone":"ap-south-1b"}}]'
kubectl -n bank delete pod postgres-0
```

## 3. Investigate (illustrative)
```bash
kubectl -n bank get pods postgres-0
# postgres-0   0/1   Pending   0   4m
kubectl -n bank describe pod postgres-0 | tail
# Warning FailedScheduling  0/6 nodes are available: 3 node(s) had volume node affinity conflict, 3 node(s) didn't match Pod's node affinity/selector.
kubectl -n bank get pvc data-postgres-0 -o wide                    # Bound
kubectl get pv pvc-... -o jsonpath='{.spec.nodeAffinity}{"\n"}'
# {"required":{"nodeSelectorTerms":[{"matchExpressions":[{"key":"topology.ebs.csi.aws.com/zone","operator":"In","values":["ap-south-1a"]}]}]}}
kubectl get nodes -L topology.kubernetes.io/zone                    # any Ready node in ap-south-1a with capacity?
aws ec2 describe-volumes --volume-ids vol-0abc... --query 'Volumes[].{az:AvailabilityZone,state:State}'
```
Other variants with the same family of symptoms:
- Pod `ContainerCreating` and `FailedAttachVolume ... Volume is already attached to node i-0xyz` -> old node not terminated yet; detach delay (up to about 6 min).
- `AccessDeniedException: kms:CreateGrant` -> CSI role lacks KMS permissions for the encrypted volume (PVC Pending, event from `ebs.csi.aws.com`).
- PVC Pending, `waiting for first consumer` -> normal with `WaitForFirstConsumer`.

## 4. Root cause
The PV is an EBS volume in `ap-south-1a`; the scheduler may only place the pod on nodes in that AZ. Nodes in `1a` were gone or full (or the pod was forced to another AZ), and the node-scaling logic (Karpenter) had not been asked for a node in `1a`.

## 5. Fix
- Bring capacity back in the **same AZ**: allow `ap-south-1a` in the NodePool/node group, scale it, then the pod schedules and attaches.
- If the AZ is lost for real: restore from snapshot into a new volume in another AZ, create a PVC bound to it, scale the StatefulSet.
- For the KMS variant: add `kms:CreateGrant`, `kms:Decrypt`, `kms:GenerateDataKeyWithoutPlaintext` for the CSI role in the key policy.

## 6. Prevention
- `volumeBindingMode: WaitForFirstConsumer` ([code/storageclass-gp3.yaml](../../code/storageclass-gp3.yaml)).
- Node capacity in **every** AZ (managed node group per AZ, Karpenter with 3 AZs, topology spread).
- Databases on **RDS Multi-AZ**, not in-cluster EBS. In-cluster stateful workloads: one replica per AZ (StatefulSet with topology spread) and replication at app level.
- Snapshots (CSI VolumeSnapshot / AWS Backup) tested with a restore drill; `reclaimPolicy: Retain` for critical volumes.
- Alert: pod Pending > 5 min with PVC bound.

## 7. Interview: 30-second answer
"`volume node affinity conflict` means the pod's EBS volume is in one AZ and no schedulable node exists there. I read the PV's node affinity for the zone, list nodes by zone, and restore capacity in that AZ, since EBS can't cross AZs. To prevent it I use `WaitForFirstConsumer`, capacity in all AZs and topology spread, and I keep real databases on RDS Multi-AZ."

## 8. Interview: commands to show
`kubectl describe pod`, `kubectl get pv -o yaml | grep -A8 nodeAffinity`, `kubectl get nodes -L topology.kubernetes.io/zone`, `aws ec2 describe-volumes`, `kubectl describe pvc`.

## 9. Interview: likely follow-ups
- **Same as scenario 19?** Same mechanism (volume pinned), different pin (node vs AZ).
- **Can the volume move?** Not across AZs: snapshot and restore.
- **Why WaitForFirstConsumer?** The scheduler decides the node/AZ first, then the volume is created there.
- **EFS?** Multi-AZ shared filesystem, avoids AZ pinning, slower.
- **Why is the database not simply in a StatefulSet?** Failover, backups, patching, single-AZ EBS: RDS solves those.
