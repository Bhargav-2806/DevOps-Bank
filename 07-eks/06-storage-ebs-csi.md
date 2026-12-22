# 06. Storage on EKS: EBS CSI, gp3, AZ rules

> **Status: theory + code. Nothing run on AWS. Outputs illustrative.**
> **Tools.** Open source: Longhorn, Rook-Ceph, OpenEBS, Velero (backup). Banks: **EBS CSI (gp3) for pods, EFS for shared files, RDS for databases**, AWS Backup / Kasten K10 for backups. Interview line: "EBS is block storage in ONE AZ, attached to one node; for a database I'd rather run RDS Multi-AZ than a StatefulSet."
> **Local vs EKS.** KIND: `local-path` StorageClass, data lives on one node (scenario 19: draining the DB node = outage). EKS: the **EBS CSI driver** provisions real EBS volumes.

## How it works
1. Add-on `aws-ebs-csi-driver` (controller Deployment + node DaemonSet). Controller needs an IAM role (IRSA) with `AmazonEBSCSIDriverPolicy` (see terraform).
2. A **StorageClass** `gp3` ([code/storageclass-gp3.yaml](code/storageclass-gp3.yaml)) with `provisioner: ebs.csi.aws.com`.
3. A PVC (from the chart's `volumeClaimTemplates`, `storageClassName: ""` = default class) creates an EBS volume, attaches it to the node, mounts it in the pod.

## Facts to remember
- **EBS volumes live in ONE AZ.** A pod using it can only run on a node in that AZ. If the node dies, the replacement must be in the **same AZ** (a StatefulSet pod can be stuck `Pending` when that AZ has no capacity). Scenario 06.
- `volumeBindingMode: WaitForFirstConsumer`: volume is created **after** the pod is scheduled, in the pod's AZ. The default `Immediate` creates it first in a random AZ and then the pod may be unschedulable ("volume node affinity conflict", same message we saw on KIND in scenario 19).
- **gp3** vs gp2: gp3 is cheaper and lets you set IOPS/throughput independent of size (baseline 3000 IOPS, 125 MB/s). Make gp3 the default; gp2 is the legacy default class on new clusters.
- **Expansion**: `allowVolumeExpansion: true`, then edit PVC size (online for ext4/xfs). You can only grow, and wait about 6 hours before changing the same volume again.
- **Encryption**: `encrypted: "true"` + bank CMK `kmsKeyId`. The CSI role (and node role in some paths) needs KMS key permissions: missing KMS grant gives `AccessDeniedException` on create/attach.
- **Single-attach**: `ReadWriteOnce` = one node at a time. Shared storage = **EFS CSI** (ReadWriteMany, multi-AZ, NFS).
- **Backup**: `VolumeSnapshot` (CSI snapshots) + AWS Backup. Test restore, not just backup.
- **Reclaim**: `Delete` removes the EBS volume when the PVC is deleted; use `Retain` + snapshots for critical data.

## Mapping to DevOps-BANK
The `postgres` StatefulSet in the chart stands in for **RDS PostgreSQL Multi-AZ** (storage encrypted, automated backups, point-in-time recovery, failover in about 60-120 s). On EKS: `postgres.enabled: false`, `api.dbHost` = RDS endpoint, DB password from Secrets Manager. Keep the StatefulSet only for dev. If asked "why not run Postgres on EKS?": operational burden, backups, failover, patching, and the single-AZ EBS limitation.

## Commands
```bash
# ILLUSTRATIVE
kubectl apply -f 07-eks/code/storageclass-gp3.yaml
kubectl get sc
kubectl -n bank get pvc,pv
kubectl describe pv <pv> | grep -i -A3 "NodeAffinity"          # topology.ebs.csi.aws.com/zone in [ap-south-1b]
aws ec2 describe-volumes --volume-ids vol-0abc... --query 'Volumes[].{az:AvailabilityZone,state:State,att:Attachments}'
kubectl -n kube-system logs deploy/ebs-csi-controller -c csi-provisioner | tail
```

## How to explain in an interview
**30-second answer.** "On EKS I use the EBS CSI driver with a gp3 StorageClass, encrypted with a bank KMS key, `WaitForFirstConsumer` so the volume is created in the pod's AZ, and expansion enabled. I remember that an EBS volume is tied to one AZ and one node at a time, so stateful pods can only reschedule inside that AZ. That is why the bank's database is RDS Multi-AZ, and the chart's Postgres is a stand-in."

**Commands to show.** `kubectl get sc,pvc,pv`, `kubectl describe pvc/pod` (events), `kubectl get pv -o yaml | grep -A5 nodeAffinity`, `aws ec2 describe-volumes`.

**Likely follow-ups**
- *Pod Pending with "volume node affinity conflict"?* Pod scheduled/forced into another AZ than the volume: fix nodeSelector/affinity or add capacity in that AZ. Scenario 06.
- *gp3 vs io2?* io2 Block Express for very high IOPS/durability; gp3 for nearly everything else.
- *EBS vs EFS?* EBS: fast, single-AZ, RWO. EFS: shared, multi-AZ, slower, higher cost.
- *How to move a PVC to another AZ?* Snapshot -> create volume/PVC in the target AZ from snapshot.
- *Why does a deleted pod take minutes to re-attach?* Volume must detach from the old node first (force detach after 6 min, or the node is gone); the EBS CSI controller reconciles.
