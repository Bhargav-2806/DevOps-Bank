# Extra 09: Backups that were never restored (GitLab.com, January 2017), and the bank version on RDS

> **Source (real incident).** GitLab's own post-mortem: [Postmortem of database outage of January 31](https://about.gitlab.com/blog/postmortem-of-database-outage-of-january-31/).
> **Tools.** Open source: pgBackRest, WAL-G, Velero, CloudNativePG. Banks: **RDS Multi-AZ + automated backups + point-in-time recovery**, AWS Backup with vault lock (immutable), cross-region copies, quarterly restore tests as audit evidence. Interview line: "A backup is not a backup until you have restored it."
> **Local vs EKS.** Our Postgres StatefulSet is a stand-in for RDS ([06 scenarios 10 and 19](../../06-production-scenarios/19-pvc-and-storage)). Draining the DB node already showed how fragile one PVC is.

## 1. What users saw
GitLab.com down for many hours on 31 Jan 2017. About **300 GB** of production data was deleted by mistake, and roughly **6 hours of data** (projects, comments, users: about 5,000 projects, 5,000 comments, 700 users) was **permanently lost**. Git repositories were fine.

## 2. How it happened
- Replication lag during a load spike; an engineer, tired and under pressure, ran `rm -rf` on the **primary** database directory instead of the broken secondary.
- Then the team found **none of the five backup methods worked**: `pg_dump` ran with the wrong version (9.2 vs a 9.6 database) and wrote nothing, the alert emails were silently rejected (no DMARC), disk snapshots were not enabled for the DB, LVM snapshots existed but were not meant for DR.
- They recovered from a snapshot about 6 hours old; copying it over slow, throttled disks took about **18 hours**.

## 3. Investigate (what you would check *before* the incident)
```bash
aws rds describe-db-instances --query 'DBInstances[].[DBInstanceIdentifier,MultiAZ,BackupRetentionPeriod,DeletionProtection,StorageEncrypted]'
aws rds describe-db-instance-automated-backups
aws rds describe-db-snapshots --snapshot-type automated --query 'DBSnapshots[-3:].[DBSnapshotIdentifier,SnapshotCreateTime]'
aws backup list-recovery-points-by-backup-vault --backup-vault-name bank-vault
# the real test:
aws rds restore-db-instance-to-point-in-time --source-db-instance-identifier bank-db --target-db-instance-identifier bank-db-restore-test --use-latest-restorable-time
```

## 4. Root cause
Human error was only the trigger. The root cause: **backups were never monitored or restore-tested, nobody owned them**, and the restore path was slow.

## 5. Fix (the bank version)
Stop writes, restore to a **new** instance with PITR to just before the mistake, validate row counts and balances, then switch the app (Helm values: DB endpoint) and reconcile the lost window from transaction logs/queues. Never restore over the broken instance.

## 6. Prevention
- RDS: Multi-AZ, backup retention 7-35 days, **deletion protection**, KMS encryption, final snapshot required.
- AWS Backup with **Vault Lock** (nobody can delete, even admins) and a cross-region/cross-account copy.
- **Scheduled automatic restore test** that checks a query and alerts on failure; keep the report as RBI/ISO audit evidence.
- Alerts when a backup job fails (and test that the alert email arrives).
- Break-glass access for prod DB, two-person rule for destructive commands, different shell prompt colour for prod.
- Know your RPO/RTO and measure the real restore time.

## 7. Interview: 30-second answer
"GitLab's 2017 outage is my example: an engineer deleted the wrong database directory, and then all five backup mechanisms turned out not to work, because nobody had tested restores or monitored the jobs. About six hours of data was lost. For a bank I'd run RDS Multi-AZ with PITR, deletion protection, AWS Backup with a locked cross-account vault, and a scheduled automated restore test whose result is audit evidence."

## 8. Interview: commands to show
```bash
aws rds modify-db-instance --db-instance-identifier bank-db --deletion-protection --backup-retention-period 14 --apply-immediately
aws rds restore-db-instance-to-point-in-time ...        # shown above
aws backup start-restore-job --recovery-point-arn <arn> --iam-role-arn <role> --metadata '{...}'
kubectl -n bank exec postgres-0 -- pg_dump -U $USER bankdb | head     # local stand-in: prove the dump works
```

## 9. Likely follow-ups
- **RPO vs RTO?** RPO = how much data you can lose (PITR gives ~5 minutes); RTO = how long to be back (measure it by restoring).
- **Multi-AZ replaces backups?** No: it copies mistakes too (a `DROP TABLE` replicates). It protects from hardware, not from human error.
- **Data integrity after restore?** Reconcile balances against the ledger and payment-switch records; idempotency keys prevent double-posting when you replay.
