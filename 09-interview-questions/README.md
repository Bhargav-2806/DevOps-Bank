# 09-interview-questions: questions asked in real interviews

A running log. Add each question as you remember it, then point it at the scenario that answers it. Say honestly which parts you ran yourself and which you only know from reading.

| # | Question (as asked) | Where it is answered | Short version |
|---|---|---|---|
| 1 | "The banking website's CA certificate expired. How would the Ingress know, given you can't keep the certificate in a public Helm repo? How do you resolve it?" | [06/22 Expired TLS certificate](../06-production-scenarios/22-expired-tls-certificate) | The Ingress doesn't know; it serves the Secret. Chart references a Secret name only. cert-manager (key generated in cluster, auto-renew), or External Secrets from Secrets Manager/Vault, or ACM on the ALB. Fix fast by replacing the Secret (no restart). Alert on expiry with blackbox probes and cert-manager metrics. |
| 2 | "Horizontal Pod Autoscaling: a few production scenario questions." | [06/23 HPA in production](../06-production-scenarios/23-hpa-production-scenarios) and [06/14](../06-production-scenarios/14-hpa-scaling) | `<unknown>` (metrics-server/requests), stuck at max, flapping (stabilization), scaling lag, DB connection exhaustion. |
| 3 | "In Kubernetes banks deploy only frontend and backend pods. How is the DB configured, what are the best practices, how does the networking work (with diagrams), on AWS?" | [07-eks/10 Databases for bank apps](../07-eks/10-database-for-bank-apps.md) | DB is outside the cluster: RDS/Aurora Multi-AZ in isolated private subnets (or on-prem via Direct Connect). SG allows only the app SG, NetworkPolicy, TLS verify-full, Secrets Manager rotation, RDS Proxy, PITR + cross-region DR. Operator-on-K8s only selectively. |
| 4 | "If the bank's CA certificate expired, how do the Ingress and apps behave? Where do you keep the CA cert (not in a public repo)? What options do banks use, which is preferred?" | [06/22 appendix: which certificate?](../06-production-scenarios/22-expired-tls-certificate) | Say which cert: leaf, intermediate, root, internal CA. Ingress just serves the chain; clients reject it. CA public certs are not secret (trust bundle); private keys in HSM/ACM PCA/Vault. Preferred on AWS: ACM at the edge, cert-manager + private-CA issuer inside, Secrets Manager/Vault + ESO. |
| 5 | "If I delete pods manually, how do autoscaling / the HPA bring them back?" | [06/23 section G](../06-production-scenarios/23-hpa-production-scenarios) | The ReplicaSet recreates them (desired vs actual). HPA only edits the Deployment's replica count from metrics. PDBs do not block `delete`. |
| 6 | _(add the next one here)_ | | |

## How to answer any scenario question (the shape that works)
1. Restate the symptom and the impact in one sentence.
2. Say what you'd check first, in order, with the actual commands.
3. Name the root cause pattern and the immediate fix, then the permanent fix.
4. Add the monitoring/alert that would have caught it earlier.
5. Be honest about what you have run yourself versus what you know from documentation.
