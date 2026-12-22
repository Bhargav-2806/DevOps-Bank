# 10. Databases for bank apps on Kubernetes (EKS): where the DB lives and how it is connected

> **Status: theory + diagrams. Nothing run on AWS. Numbers (failover times, limits) are typical values from AWS documentation and experience: check the current docs before quoting exact figures in an interview.**
> **Tools.** Open source: PostgreSQL, CloudNativePG / Zalando / Crunchy operators, PgBouncer, Patroni, Velero. Banks: **Amazon RDS / Aurora (Multi-AZ)** in private subnets, on-prem Oracle/Exadata/mainframe for core banking reached over Direct Connect, ElastiCache (Redis), MSK (Kafka), DynamoDB for some workloads; DBAs own the database platform. Interview line: "Kubernetes runs the stateless tier. State lives in a managed, audited, backed-up database platform outside the cluster, reached over private networking."
> **Local (KIND) vs EKS.** KIND: Postgres is a StatefulSet in the same cluster (`03-helm/.../postgres.yaml`), stands in for RDS. EKS: turn that StatefulSet off, point `api.dbHost` at the RDS endpoint (see `code/values-eks-prod.yaml`). Nothing in the app changes except the host, the TLS setting and where the password comes from.

## 1. The short answer to "how do banks run the database?"
Most banks deploy **frontend and backend in Kubernetes and keep the database outside it**:
1. **Managed database service (most common on AWS):** RDS PostgreSQL/MySQL/Oracle or Aurora, Multi-AZ, in dedicated private DB subnets.
2. **On-prem / hybrid:** core banking, ledger or Oracle systems stay in the bank's data centre; EKS reaches them through Direct Connect or Site-to-Site VPN, via Transit Gateway.
3. **Database on Kubernetes through an operator** (CloudNativePG, etc.): used selectively (internal tools, non-critical, dev/test, some data stores), when the team accepts owning HA, backup, upgrades and storage. Usually not the system of record for money.
4. **Plain StatefulSet:** only for labs and dev (that is our KIND setup). No automated failover, backup or audit.

Why not the database in Kubernetes for production banking: availability and failover are built in to RDS/Aurora (Multi-AZ, automated backups, point-in-time recovery), patching and minor upgrades are managed, encryption with KMS and audit logs are standard, DBAs and auditors already know the platform, Kubernetes node upgrades and drains do not touch the data (see scenarios 18 and 19 for what happens when they do), and data residency and RBI-type controls are easier to evidence on a managed service in an Indian region.

## 2. Diagram: network layout on AWS (the one to draw in the interview)
```
                                   Internet / customers
                                            |
                          Route 53  ->  CloudFront / WAF / Shield
                                            |  HTTPS 443  (ACM certificate)
 +-------------------------------------- VPC 10.0.0.0/16 (ap-south-1, three AZs) ----------------------------------------+
 |                                                                                                                         |
 |   PUBLIC subnets  (a, b, c)       [ ALB / NLB ]       [ NAT gateways ]    <- the only things with public exposure      |
 |                                        |                    ^ outbound only (OS updates, 3rd-party APIs)               |
 |  - - - - - - - - - - - - - - - - - - -|- - - - - - - - - - -|- - - - - - - - - - - - - - - - - - - - - - - - - - - - - |
 |   PRIVATE-APP subnets (a, b, c)        v                    |                                                          |
 |      EKS worker nodes (Karpenter)                                                                                       |
 |       [ NGINX ingress ] --> [ frontend pods ] --> [ backend pods x N (HPA) ] --+                                       |
 |                                                         |   NetworkPolicy:      |                                       |
 |                                       IRSA / Pod Identity|   backend -> DB only  | 5432 TLS                              |
 |                                                         v                       |                                       |
 |                         Secrets Manager / KMS (VPC endpoints, no internet)      |                                       |
 |  - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - |- - - - - - - - - - - - - - - - - - - - |
 |   PRIVATE-DB subnets (a, b, c)  - no route to the internet, no NAT -            v                                       |
 |        [ RDS / Aurora WRITER (AZ-a) ] <==== synchronous replication ====> [ STANDBY or READER (AZ-b) ]                   |
 |             ^ endpoint: mydb.xxxx.ap-south-1.rds.amazonaws.com (DNS; flips to the standby on failover)                   |
 |        [ RDS Proxy / PgBouncer ] (optional)           [ read replica ] (reporting)                                      |
 |                                                                                                                         |
 +-----------------------------------------------------------------------------------------------------------------------+
        |  Direct Connect / VPN  via Transit Gateway                          |  backups: automated snapshots + PITR (KMS-encrypted),
        v                                                                     v  cross-region snapshot copy for DR (ap-south-2)
   On-prem data centre: core banking DB, mainframe, HSM, ADCS
```
**Rules the diagram shows (and you should say out loud):**
- Three tiers of subnets: **public** (load balancer, NAT), **private app** (nodes and pods), **isolated DB** (no internet route at all).
- **Security groups** are the main DB firewall: the DB security group allows `5432` **only** from the EKS node/pod security group (or from the RDS Proxy group), never from `0.0.0.0/0`. With "security groups for pods" you can allow only the backend pods, not every pod on the node.
- **Kubernetes NetworkPolicy** is the second layer (our chart: `allow-api-to-postgres`): only the backend may open a connection to the DB address, and the frontend cannot.
- The DB is **not publicly accessible** (`PubliclyAccessible=false`); humans reach it through a bastion/SSM Session Manager or a controlled admin path with MFA and audit, not by `kubectl port-forward` in prod.
- AWS services (Secrets Manager, KMS, ECR, S3) are reached through **VPC endpoints**, so the DB and app subnets do not need internet access.

## 3. Diagram: what happens on one request (connectivity step by step)
```
 1. Customer ---HTTPS---> ALB/NLB (ACM cert)                              TLS ends here (or is re-encrypted to the ingress)
 2. ALB ---------------> NGINX Ingress ----------> frontend pod ----------> backend pod   (Services are ClusterIP, pod IPs are VPC IPs)
 3. backend pod starts:  reads DB password   <-- Secrets Manager via IRSA/Pod Identity (or External Secrets -> K8s Secret)
 4. backend pod ---DNS---> mydb.xxxx...rds.amazonaws.com  -->  private IP in a DB subnet
 5. backend pod ---TCP 5432 + TLS (verify-full, RDS CA bundle)---> RDS writer
 6. Allowed because:  (a) route table: app subnet -> DB subnet (local VPC route)
                      (b) DB security group: source = node/pod SG
                      (c) NetworkPolicy egress rule allows 5432 to the DB CIDR
                      (d) DB user/password (or IAM DB authentication) is valid
 7. Failover (AZ failure): RDS promotes the standby and updates the DNS name; typically within a minute or two.
    The app must re-resolve DNS (low TTL, no infinite JVM DNS cache), drop broken pooled connections and retry.
```
Pods use **VPC CNI**, so a pod has a real VPC IP and the DB sees traffic from the pod/node security group. With plain node networking that is the node SG.

## 4. Diagram: database on Kubernetes with an operator (the less common option)
```
   AZ-a                         AZ-b                         AZ-c
 +-------------+            +-------------+            +-------------+
 | pg-1 PRIMARY|--WAL stream->| pg-2 REPLICA|            | pg-3 REPLICA|
 |  EBS gp3 vol|            |  EBS gp3 vol|            |  EBS gp3 vol|     one PVC per pod, volume is pinned to its AZ
 +------+------+            +-------------+            +-------------+
        | continuous WAL + base backups  ---->  S3 (versioned, Object Lock)  ---->  restore / PITR
 Services:  pg-rw -> primary only,   pg-ro -> replicas      Operator: failover, switchover, backups, rolling minor upgrades
 Needs: pod anti-affinity across AZs, PDBs, EBS CSI, dedicated node group (tainted), restore drills, DBA ownership
```
Use it when you must (portability, cost, specific extensions, internal platforms). You own: failover tests, backups and restore drills, storage performance and growth, major version upgrades, and the audit trail.

## 5. Best practices checklist (real-world)
**Availability and recovery**
- Multi-AZ (RDS) or Aurora with readers; tested failover; define **RTO/RPO**; PITR enabled; backup retention matched to policy; snapshots copied to a second region for DR; **restore drills** (scenario 09 in `08-prod-issues-extra`).
- Deletion protection on; final snapshot required; separate AWS account/KMS key for backups where policy requires.

**Network and access**
- Isolated DB subnets, DB SG allows only app SGs, no public access, private endpoints; NetworkPolicy default-deny with an explicit app-to-DB rule.
- Humans: SSO + MFA, SSM Session Manager or a bastion, just-in-time access, session logging. Apps: dedicated DB users with least privilege (no superuser), one user per service.

**Credentials and encryption**
- No passwords in Git or values files: Secrets Manager with rotation (alternating users to avoid the failure window in scenario 16), delivered by External Secrets / CSI; or **IAM database authentication** (short-lived tokens, pods use IRSA/Pod Identity).
- Encryption at rest with KMS (customer-managed key), **TLS in transit** with `verify-full` and the RDS CA bundle in the app truststore; plan for CA bundle rotation (see scenario 22 appendix).
- Audit: pgaudit / Database Activity Streams, CloudTrail, enhanced monitoring; ship logs to the SIEM.

**Capacity and connections**
- Connection budget: `maxReplicas x poolSize x services <= max_connections` with headroom (scenario 23 F). Use **RDS Proxy / PgBouncer** to absorb many pods and failover reconnect storms.
- Right-size pools, set statement and connection timeouts, retry with backoff, circuit breakers, read replicas for reporting, alerts on connections, replication lag, storage, CPU, IOPS.

**Change management**
- Schema migrations as a separate controlled job (Flyway/Liquibase) with backward-compatible steps, run once, not in every pod start; expand/contract so a rolling deploy and rollback both work (a rolled-back app must still work against the new schema).
- Maintenance windows, blue/green or minor-version upgrades rehearsed in QA.

## 6. Mapping to this project
| Topic | KIND today | EKS |
|---|---|---|
| DB | Postgres StatefulSet in `bank` | RDS/Aurora Multi-AZ; disable the StatefulSet (chart switch noted in the 07-eks README) |
| Host | `postgres` Service | `api.dbHost` = RDS endpoint (or an `ExternalName` Service) |
| Password | Secret `bank-db`, created outside Helm | Secrets Manager rotation + External Secrets / CSI |
| Firewall | NetworkPolicy `allow-api-to-postgres` | NetworkPolicy + RDS security group |
| Failure drills | scenarios 10 (DB down), 16 (rotation), 19 (PVC/drain), 23F (connections) | same symptoms; failover is DNS flip, plus `describe-db-instances` / RDS events |

## 7. Interview: 30-second answer
"In most banks the Kubernetes cluster runs only the stateless frontend and backend; the database is a managed service outside it, on AWS RDS or Aurora Multi-AZ in private DB subnets with no internet route. Traffic goes customer, WAF, ALB or NLB, ingress, frontend, backend, and the backend connects to the RDS endpoint over TLS on 5432. The DB security group only allows the app's security group, and a NetworkPolicy limits which pods can reach it. Passwords come from Secrets Manager with rotation through IRSA or External Secrets, never from Git. Backups, PITR and a cross-region copy handle recovery, and RDS Proxy or PgBouncer protects the database from connection storms when the HPA scales out. Core banking often stays on-prem and is reached through Direct Connect. Running the database inside Kubernetes with an operator is possible but I'd only do it for non-critical data or when the team owns failover and restore testing."

## 8. Interview: commands to show
```bash
kubectl -n bank get cm accounts-api-config -o yaml | grep DB_HOST          # where the app points
kubectl -n bank get networkpolicy allow-api-to-postgres -o yaml
kubectl -n bank exec deploy/accounts-api -- sh -c 'getent hosts $DB_HOST'  # DNS answer (private IP)
# AWS (illustrative):
aws rds describe-db-instances --db-instance-identifier bank-prod --query 'DBInstances[0].[MultiAZ,PubliclyAccessible,StorageEncrypted,Endpoint.Address]'
aws ec2 describe-security-groups --group-ids <rds-sg> --query 'SecurityGroups[0].IpPermissions'
aws rds describe-events --source-type db-instance --duration 120          # failover events
```

## 9. Interview: likely follow-up questions with answers
- **Why not run the DB in a pod?** You inherit HA, backup, restore testing, upgrades and storage failure handling; node drains and AZ-bound volumes make it risky (scenario 19). Managed DB gives that out of the box with audit evidence.
- **When would you run it in Kubernetes?** Platform teams with DBA skills, an operator with tested backups, non-critical or ephemeral data, regions or environments without a managed service.
- **How does the pod find the DB after a failover?** The RDS endpoint is a DNS name that points to the new writer. The app needs short DNS caching, validated/evicting pool connections and retries.
- **How do you secure the connection?** Private subnets, SG allow-list, NetworkPolicy, TLS `verify-full`, least-privilege DB user, secrets from Secrets Manager or IAM auth, no public access.
- **How is the DB reached from on-prem or other VPCs?** Direct Connect or VPN to a Transit Gateway; route tables and SGs allow only specific CIDRs; DNS resolution via Route 53 Resolver endpoints.
- **Aurora vs RDS?** Aurora: shared storage across AZs, fast failover and up to 15 readers; RDS: standard engine with a synchronous standby. Choose by workload, cost and licence (Oracle).
- **What about caches and queues?** ElastiCache (Redis) and MSK/SQS follow the same pattern: private subnets, SG allow from the app SG, TLS, credentials from Secrets Manager.
- **How do you stop the HPA from overwhelming the DB?** Connection budget, pooler, sane `maxReplicas`, backpressure and timeouts (scenario 23 F).
- **Where do you run migrations?** In a controlled pre-deploy job (Helm hook or pipeline stage), backward compatible, not at every pod start.
- **Data residency?** Keep the primary and backups in the approved Indian regions (for example Mumbai, with Hyderabad as the DR pair) and use KMS keys scoped to the account.
