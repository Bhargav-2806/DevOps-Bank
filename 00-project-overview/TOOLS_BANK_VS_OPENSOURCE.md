# Tools: Open Source vs What Banks Use

## The real rule (interview point)
Banks do **not** ban open source. They ban open source that is **unapproved, unsupported,
unscanned or unmaintained**. A tool gets into a bank only if:
1. It is actively maintained (CNCF graduated, or a vendor gives support and an SLA).
2. It passes security review: CVE scanning, licence review, pulled from the bank's internal registry.
3. It meets audit and regulation (RBI): logs kept, data stays in India, access controlled.
4. Someone is accountable for it: a vendor contract, or an internal team that owns it.

Proof: HDFC Bank's Enterprise Payment Hub runs on Kubernetes with open-source CNCF projects
(Helm, Prometheus, OpenTelemetry, KEDA, Dapr, Chaos Mesh) on AWS and GCP. Source: CNCF case study (below).

## The table

| Area | Popular open source (community) | Trusted 3rd-party / enterprise (what banks buy) | AWS-native | DevOps-BANK uses |
|---|---|---|---|---|
| Kubernetes platform | Vanilla K8s, kubeadm, K3s, Rancher RKE2 | **Red Hat OpenShift** (very common in Indian banks), VMware Tanzu, SUSE Rancher Prime | **EKS** | KIND locally -> EKS |
| Packaging / deploy | **Helm**, Kustomize | Helm (yes, banks use it), OpenShift templates | - | **Helm** |
| GitOps / CD | ArgoCD, Flux | OpenShift GitOps (supported Argo), Akuity, Harness | CodePipeline / CodeDeploy | Helm CLI only |
| CI | Jenkins, GitLab CE, Tekton | GitHub Enterprise, GitLab Ultimate, CloudBees Jenkins, Azure DevOps | CodeBuild | GitHub Actions (later) |
| Ingress / L7 | ~~ingress-nginx~~ (retired Mar 2026), Traefik, HAProxy, Contour | **F5 NGINX Plus / F5 BIG-IP**, Citrix NetScaler, Kong Enterprise | ALB (AWS Load Balancer Controller), API Gateway | **F5 NGINX Ingress Controller (OSS edition)** |
| WAF / DDoS | ModSecurity | F5 WAF, Akamai, Imperva, Cloudflare | AWS WAF, Shield | Theory |
| Service mesh | Istio, Linkerd | OpenShift Service Mesh, Tetrate, Solo.io | VPC Lattice | Not used |
| Secrets | Vault (now BSL licence, not OSS), OpenBao, Sealed Secrets, External Secrets | **HashiCorp Vault Enterprise, CyberArk**, Thales HSM | **Secrets Manager, KMS, CloudHSM** | K8s Secret -> Secrets Manager |
| Metrics / dashboards | **Prometheus, Grafana** | **Dynatrace, AppDynamics**, Datadog, New Relic | CloudWatch Container Insights, Managed Prometheus / Grafana | metrics-server, `kubectl top` |
| Logging / SIEM | ELK/EFK, Loki, Fluent Bit | **Splunk**, Elastic (paid), IBM QRadar | CloudWatch Logs, OpenSearch | `kubectl logs` |
| Tracing | Jaeger, OpenTelemetry | Dynatrace, AppDynamics | X-Ray, ADOT (AWS OpenTelemetry) | Not used |
| Image registry | Harbor, Docker Hub | **JFrog Artifactory**, Sonatype Nexus Pro | **ECR** | `kind load` |
| Image scanning | Trivy, Grype, Clair | Prisma Cloud, Aqua, Snyk, Wiz, Qualys | ECR scanning (Amazon Inspector) | Theory |
| Code quality / SAST | SonarQube Community | SonarQube Enterprise, Checkmarx, Fortify, Veracode | CodeGuru | Not used |
| Admission policy | OPA Gatekeeper, Kyverno | Red Hat ACS (StackRox), Prisma Cloud | - | **Pod Security Admission (built-in)** |
| Runtime security | Falco | CrowdStrike Falcon, Prisma Cloud, Aqua, Sysdig Secure | GuardDuty EKS Runtime Monitoring | Theory |
| CNI / network policy | Calico, Cilium | Calico Enterprise (Tigera), Isovalent Enterprise | **VPC CNI + network policy** | kindnet NetworkPolicy |
| Autoscaling | KEDA, Cluster Autoscaler, Karpenter | (mostly open source even in banks) | Karpenter, EKS Auto Mode | **HPA** |
| Backup / DR | Velero | Veeam Kasten K10, Trilio, Portworx | AWS Backup, EBS snapshots | Theory |
| Infra as Code | OpenTofu, Ansible (Terraform is now BSL) | Terraform Enterprise / HCP, Ansible Automation Platform | CloudFormation, CDK | Later |
| Chaos testing | Chaos Mesh, Litmus | Gremlin | AWS Fault Injection Service | Manual break scenarios |
| Database | PostgreSQL, MySQL | **Oracle** (core banking), IBM Db2, MS SQL | RDS, Aurora | **PostgreSQL** |

**Bold** = most common choice in Indian banks / what we use.

## Why banks pay for the "enterprise" column
- **Support SLA**: a P1 at 2 AM needs a vendor engineer on call, not a GitHub issue.
- **Patched CVEs on a schedule**: auditors ask "who patches this, and how fast?"
- **Compliance evidence**: RBI and internal audit need reports, access logs and certifications.
- **Data localisation**: payment data must stay in India, so SaaS tools that send data abroad are blocked.
- **Single accountability**: one contract, one owner.

## 30-second interview answer
> "Banks don't avoid open source; they avoid unsupported open source. HDFC's own payment
> platform runs on Kubernetes with Helm and Prometheus. The rule is that every tool must be
> maintained, scanned, approved and owned. So we use CNCF-graduated tools like Helm,
> AWS-native services like Secrets Manager and ECR, and enterprise editions like Vault
> Enterprise or Dynatrace where we need a support SLA. A good example is ingress-nginx:
> it was retired in March 2026, so a bank has to move to a maintained controller, because
> an unpatched internet-facing component is a compliance finding."

## Sources (public case studies)
- HDFC Bank, Enterprise Payment Hub on Kubernetes with Helm, Prometheus, KEDA, OpenTelemetry: https://www.cncf.io/case-studies/hdfc/
- Bank of India on Red Hat OpenShift: https://www.redhat.com/en/resources/bank-of-india-case-study
- Karnataka Bank on Red Hat OpenShift + IBM Cloud Pak: https://www.ibm.com/case-studies/karnataka-bank
- Axis Bank partnered with Red Hat for OpenShift: https://live.theasianbanker.com/video/axis-bank-transitions-to-microservices-and-multi-cloud-technology-to-be-future-ready
- DBS Tech India platform with Vault, JFrog, ArgoCD, Prometheus, Grafana, ELK: https://www.dbs.com/dbstechindia/modernising-banking-infrastructure-with-kubernetes-gitops-and-cloud.html
- ttb (Thailand) standardised on OpenShift + Dynatrace: https://redhat.com/en/resources/ttb-case-study
- ingress-nginx retirement: https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/
- F5 NGINX Ingress Controller (open source, Apache 2.0): https://community.f5.com/kb/technicalarticles/the-ingress-nginx-alternative-f5-nginx-ingress-controller-for-the-long-term/345041

Tool lists in the "enterprise" column are typical market choices, not a claim that any one bank uses all of them.
