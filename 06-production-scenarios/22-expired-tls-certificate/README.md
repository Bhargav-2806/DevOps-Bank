# Scenario 22: Expired TLS certificate on the banking site (and keeping certs out of a public Helm repo)

> **Status.** Written for you to run yourself on `bank-prod`. Nothing here was executed when it was written, so the "expected" outputs come from how Kubernetes, cert-manager and openssl normally behave. Replace them with what you actually see, and tell me if a step differs so I can fix the doc.
>
> **Tools.** Open source: cert-manager (issue + auto-renew), External Secrets Operator (sync from a vault), Sealed Secrets / SOPS (encrypted in Git), Prometheus + blackbox-exporter (expiry alerts), `cmctl`. Banks: an internal or commercial CA (Venafi, DigiCert, Entrust, HashiCorp Vault PKI, Microsoft ADCS) behind cert-manager issuers or ESO, HSM-backed keys, **AWS ACM on the ALB/NLB** for internet-facing sites, and a certificate inventory with owners and change tickets. Interview line: "A certificate is a deadline. Automation renews it, monitoring proves it renewed."
> **Local (KIND) vs EKS.** Same Ingress `tls:` block and same cert-manager. On EKS the public site often terminates TLS at an ALB/NLB with an ACM certificate (auto-renewed, private key never visible to you), and cert-manager or ESO handles internal and in-cluster TLS.

## 1. What users saw
Browsers: "Your connection is not private", `NET::ERR_CERT_DATE_INVALID`. The mobile app and partner APIs fail the TLS handshake. `curl` says `SSL certificate problem: certificate has expired` (exit code 60).

The confusing part for the on-call: **pods are Running, endpoints are healthy, the Ingress is accepted, in-cluster HTTP checks are green, and no alert fires.** Only clients that check the certificate date are broken.

## 2. How to break it (hands-on on KIND)
Everything below uses a throw-away host `bank.local` and a **separate Ingress** (`bank-tls-lab`), so the real chart and `http://localhost` are not touched. `--resolve` replaces editing `/etc/hosts`. Port 443 is already mapped by `01-local-setup/kind-bank-prod.yaml`.

### A. Make a certificate that is already expired
macOS ships LibreSSL; if `-addext` fails use Homebrew OpenSSL (`brew install openssl`, then `/opt/homebrew/opt/openssl/bin/openssl`).
```bash
mkdir -p ~/tls-lab && cd ~/tls-lab
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 365 -subj "/CN=Bank Lab CA"
openssl req -newkey rsa:2048 -nodes -keyout bank.key -out bank.csr -subj "/CN=bank.local" -addext "subjectAltName=DNS:bank.local"

cat > ca.cnf <<'EOF'
[ca]
default_ca = lab
[lab]
dir = .
database = index.txt
new_certs_dir = .
serial = serial
default_md = sha256
policy = pol
copy_extensions = copy
unique_subject = no
[pol]
commonName = supplied
EOF
touch index.txt; echo 01 > serial

# an "old" leaf that expired in Jan 2024, and a valid one for the fix later
openssl ca -config ca.cnf -batch -notext -cert ca.crt -keyfile ca.key -in bank.csr -out bank-expired.crt -startdate 20240101000000Z -enddate 20240102000000Z
openssl ca -config ca.cnf -batch -notext -cert ca.crt -keyfile ca.key -in bank.csr -out bank-valid.crt -days 30
openssl x509 -in bank-expired.crt -noout -subject -dates
```

### B. Put it on the Ingress the "manual" way
```bash
kubectl config use-context kind-bank-prod
kubectl -n bank create secret tls bank-tls-manual --cert=bank-expired.crt --key=bank.key
kubectl apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: { name: bank-tls-lab, namespace: bank }
spec:
  ingressClassName: nginx
  tls: [{ hosts: [bank.local], secretName: bank-tls-manual }]
  rules:
    - host: bank.local
      http:
        paths:
          - { path: /api, pathType: Prefix, backend: { service: { name: accounts-api,  port: { name: http } } } }
          - { path: /,    pathType: Prefix, backend: { service: { name: netbanking-ui, port: { name: http } } } }
EOF
```

### C. See exactly what users see
```bash
curl -sS --resolve bank.local:443:127.0.0.1 --cacert ca.crt https://bank.local/api/info
#  expected: curl: (60) SSL certificate problem: certificate has expired
curl -ksS --resolve bank.local:443:127.0.0.1 https://bank.local/api/info      # -k skips the check: the app itself is fine
curl -i http://localhost/api/info                                              # the real site: 200, nothing is wrong inside
openssl s_client -connect localhost:443 -servername bank.local -CAfile ca.crt </dev/null 2>/dev/null | grep -E "Verify return"
#  expected: Verify return code: 10 (certificate has expired)
```
Point to make in the interview: **the Ingress controller does not check expiry.** It serves whatever certificate is in the Secret. Something else has to know the date.

## 3. Investigate (runbook, in order)
1. **Which certificate is expired, and where is TLS terminated?** Leaf, intermediate or root? At a CDN/WAF, the ALB/NLB (ACM), or the in-cluster Ingress?
```bash
echo | openssl s_client -connect <host>:443 -servername <host> -showcerts 2>/dev/null | openssl x509 -noout -subject -issuer -dates -serial
curl -vI https://<host> 2>&1 | grep -iE "expire|issuer|subject|verify"
```
   An expired **intermediate or CA** shows up as the date failing on a cert further up the chain (`s_client` prints `depth=1` / `depth=2` with `error 10`). A missing intermediate shows `unable to get local issuer certificate` instead.
2. **What is in the cluster?**
```bash
kubectl -n bank get ingress bank-tls-lab -o jsonpath='{.spec.tls}'; echo
kubectl -n bank get secret bank-tls-manual -o jsonpath='{.data.tls\.crt}' | base64 --decode | openssl x509 -noout -enddate -subject
kubectl -n nginx-ingress logs deploy/nginx-ic-nginx-ingress-controller --tail=30     # reload / secret warnings
```
3. **If cert-manager owns it, why did renewal not happen?** Follow the chain Certificate -> CertificateRequest -> Order -> Challenge:
```bash
kubectl get certificate -A                                    # READY, and look at the AGE of the Secret
kubectl -n bank describe certificate bank-tls                 # Events + condition "Issuing"
kubectl -n bank get certificaterequest,order,challenge
kubectl -n bank describe challenge <name>                     # ACME HTTP-01 / DNS-01 failure reason
kubectl -n cert-manager logs deploy/cert-manager --tail=50
cmctl status certificate bank-tls -n bank                     # if cmctl is installed
```
   Typical causes: issuer deleted or its credentials expired (ACME account, Vault token, DNS-01 IAM role), HTTP-01 challenge blocked by a NetworkPolicy or a redirect rule, CA rate limits, an internal CA that is itself expiring, cert-manager not running or upgraded badly, a Secret managed by hand that nobody put in a calendar.

## 4. Root cause
The certificate reached `notAfter` because renewal was manual or silently failing, and **no monitoring watched the expiry date as seen by clients**. Kubernetes health checks (probes, endpoints, HTTP 200 inside the cluster) never look at certificate dates, so every internal signal stayed green.

## 5. Fix
**Immediate (minutes), no pod restart:** put a valid cert in the same Secret. The F5 NGINX Ingress Controller watches Secrets and reloads NGINX by itself.
```bash
kubectl -n bank create secret tls bank-tls-manual --cert=bank-valid.crt --key=bank.key --dry-run=client -o yaml | kubectl apply -f -
sleep 5
curl -sS --resolve bank.local:443:127.0.0.1 --cacert ca.crt https://bank.local/api/info      # expected: JSON, no TLS error
```
Production-real version: issue a new cert from the CA, test the chain (`openssl verify -CAfile chain.pem leaf.pem`), update the Secret / secrets-manager entry, confirm from outside with `openssl s_client`, then raise the incident record and add the cert to the inventory. If the **CA or intermediate** expired: re-issue the chain, ship the new intermediate in the served chain, and distribute the new root to every client that pins or trusts it (a public example: older clients broke when the Let's Encrypt cross-signed root expired on 30 Sep 2021).

**Permanent: let cert-manager issue and renew (lab).**
```bash
helm repo add jetstack https://charts.jetstack.io && helm repo update
helm upgrade --install cert-manager jetstack/cert-manager -n cert-manager --create-namespace --set crds.enabled=true --atomic --wait
#  if the KIND nodes cannot pull from quay.io, preload the images like 04-ingress/install.sh does

kubectl apply -f - <<'EOF'
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: { name: selfsigned }
spec: { selfSigned: {} }
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: { name: bank-ca, namespace: cert-manager }
spec:
  isCA: true
  commonName: bank-lab-ca
  secretName: bank-ca
  privateKey: { algorithm: ECDSA, size: 256 }
  issuerRef: { name: selfsigned, kind: ClusterIssuer }
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: { name: bank-ca-issuer }
spec: { ca: { secretName: bank-ca } }
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: { name: bank-tls, namespace: bank }
spec:
  secretName: bank-tls
  dnsNames: [bank.local]
  duration: 1h            # cert-manager minimum; real bank certs: 90 days or less
  renewBefore: 55m        # renews 5 minutes after issue, so you can WATCH a renewal
  privateKey: { algorithm: ECDSA, size: 256, rotationPolicy: Always }
  issuerRef: { name: bank-ca-issuer, kind: ClusterIssuer }
EOF
kubectl -n bank get certificate bank-tls -w          # READY True

# point the lab Ingress at the managed Secret and trust the lab CA
kubectl -n bank patch ingress bank-tls-lab --type=json -p='[{"op":"replace","path":"/spec/tls/0/secretName","value":"bank-tls"}]'
kubectl -n cert-manager get secret bank-ca -o jsonpath='{.data.tls\.crt}' | base64 --decode > ~/tls-lab/bank-ca.crt
curl -sS --resolve bank.local:443:127.0.0.1 --cacert ~/tls-lab/bank-ca.crt https://bank.local/api/info
```
**Watch it renew itself (about 5 minutes):**
```bash
show() { echo | openssl s_client -connect localhost:443 -servername bank.local 2>/dev/null | openssl x509 -noout -serial -enddate; }
show; sleep 330; show          # expected: the serial changes, no restart, no human
kubectl -n bank describe certificate bank-tls | grep -iE "renew|issued|not after"
```

**Make a renewal fail silently (this is the real-world trap):** remove the issuer, then wait for the next renewal.
```bash
kubectl delete clusterissuer bank-ca-issuer
sleep 330
kubectl -n bank get certificate bank-tls                      # expected: READY still True (old cert is still valid for ~50 min)
kubectl -n bank describe certificate bank-tls | tail -15      # expected: Issuing condition / events complaining about the issuer
kubectl -n bank get certificaterequest                        # a request that never gets approved/issued
# restore: re-apply the bank-ca-issuer ClusterIssuer from above, then
cmctl renew bank-tls -n bank        # or: kubectl -n bank delete certificaterequest --all
```
Lesson: `Ready=True` does not mean "renewal works". It only means the current cert is valid, which is why the alerts below look at renewal time and days left.

## 6. Prevention
### How the cert stays out of a public Helm repo
The chart should contain **only the name of the Secret**, never certificate or key material. The same pattern this project already uses for the DB password (`dbSecretName`, Secret created outside Helm).
```yaml
# values.yaml in the chart (safe to be public)
ingress:
  tls:
    enabled: true
    secretName: bank-tls        # a name, not a secret
# templates/ingress.yaml
#   {{- if .Values.ingress.tls.enabled }}
#   tls: [{ hosts: [{{ .Values.ingress.host }}], secretName: {{ .Values.ingress.tls.secretName }} }]
#   {{- end }}
```
| Option | How the cert gets into the cluster | Auto-renew | Notes for a bank |
|---|---|---|---|
| **cert-manager** | Generated **in the cluster**; the private key is never in Git or on a laptop | Yes (`renewBefore`) | Issuers: ACME, Vault PKI, Venafi, internal CA. Best default. |
| **External Secrets Operator** | Pulls cert + key from AWS Secrets Manager / Vault into a `kubernetes.io/tls` Secret | Sync yes; **issuing is still someone else's job** (pipeline or Lambda) | Good when the CA/security team owns issuing. IRSA limits who can read it. |
| **Secrets Store CSI Driver** | Mounts from Secrets Manager/Vault into a pod | Rotation poll | The Ingress controller needs a real K8s Secret, so you must enable `secretObjects` sync and have a pod mount it. Easy to get wrong. |
| **ACM on ALB/NLB (EKS)** | Referenced by ARN in the annotation, e.g. `alb.ingress.kubernetes.io/certificate-arn` | Yes (DNS validation) | Private key never exposed. Public ACM certs cannot be exported to the cluster. |
| **Sealed Secrets / SOPS** | Encrypted blob in Git, decrypted in the cluster | **No** | Keeps Git clean but you still renew by hand. Use a **private** repo; a public repo with even encrypted keys is a bad idea. |

ESO example (certificate stored in AWS Secrets Manager as JSON `{"crt": "...", "key": "..."}`):
```yaml
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: { name: bank-tls, namespace: bank }
spec:
  refreshInterval: 1h
  secretStoreRef: { name: aws-secrets-manager, kind: ClusterSecretStore }
  target:
    name: bank-tls
    template:
      type: kubernetes.io/tls
      data:
        tls.crt: "{{ .crt }}"
        tls.key: "{{ .key }}"
  data:
    - { secretKey: crt, remoteRef: { key: prod/bank/tls, property: crt } }
    - { secretKey: key, remoteRef: { key: prod/bank/tls, property: key } }
```
Also: keep real values in a **private** GitOps/values repo (or none at all), restrict RBAC on Secrets, encrypt etcd (EKS: KMS envelope encryption), and rotate the key (`rotationPolicy: Always`).

### Know before users do: monitoring and alerts
- **Probe what users see**, not just what cert-manager thinks: blackbox-exporter `probe_ssl_earliest_cert_expiry` against every public hostname. This also covers certs cert-manager does not manage (ACM, vendor, manual).
- **cert-manager metrics:** `certmanager_certificate_expiration_timestamp_seconds`, `certmanager_certificate_renewal_timestamp_seconds`, `certmanager_certificate_ready_status`.
- **AWS:** ACM CloudWatch metric `DaysToExpiry`, ACM "approaching expiration" events to EventBridge, and the AWS Config rule `acm-certificate-expiration-check`.
```yaml
# PrometheusRule (kube-prometheus-stack)
groups:
  - name: tls-expiry
    rules:
      - alert: PublicCertExpiresIn14Days
        expr: (probe_ssl_earliest_cert_expiry - time()) < 14 * 24 * 3600
        for: 10m
        labels: { severity: warning }
      - alert: PublicCertExpiresIn3Days
        expr: (probe_ssl_earliest_cert_expiry - time()) < 3 * 24 * 3600
        for: 10m
        labels: { severity: critical }          # pages
      - alert: CertManagerRenewalOverdue        # renewal time passed but cert not renewed
        expr: time() > certmanager_certificate_renewal_timestamp_seconds
        for: 1h
        labels: { severity: warning }
      - alert: CertManagerCertNotReady
        expr: certmanager_certificate_ready_status{condition="False"} == 1
        for: 10m
        labels: { severity: critical }
```
Trap to mention: while a renewal is failing the Certificate usually still says `Ready=True` (the old cert is still valid) until it actually expires, so alert on **renewal overdue** and **days left**, not only on `Ready`.

### Process
Certificate inventory with an owner per cert; renew at about two thirds of lifetime; exercise renewal in QA first; keep the CA/intermediate expiry on the same calendar; document the manual emergency procedure above; public cert lifetimes are shrinking (CA/Browser Forum ballot SC-081 steps them down towards 47 days by 2029), so manual renewal does not scale anyway.

## 7. Interview: 30-second answer
"The Ingress doesn't know a certificate expired. It just serves the Secret it is pointed at, and probes and HTTP checks inside the cluster stay green, so users get a TLS error while everything looks healthy. I'd confirm with `openssl s_client` which certificate in the chain expired and where TLS terminates, then replace the cert in the Secret; the ingress controller reloads without restarting pods. To keep it out of a public Helm repo, the chart only references a Secret name. The certificate itself comes from cert-manager, which generates the key in the cluster and renews automatically, or from External Secrets syncing Secrets Manager or Vault; on EKS an ACM cert on the load balancer is even simpler. Then I'd add blackbox expiry probes and cert-manager alerts at 14 and 3 days, so renewal is monitored and nobody is surprised again."

## 8. Interview: commands to show
`openssl s_client -connect host:443 -servername host | openssl x509 -noout -dates`, `curl -vI https://host`, `kubectl get ingress -o yaml` (tls block), `kubectl get secret -o jsonpath` + `openssl x509 -enddate`, `kubectl get certificate,certificaterequest,order,challenge -A`, `kubectl describe certificate`, `cmctl status certificate`, `cmctl renew`, `kubectl create secret tls --dry-run=client -o yaml | kubectl apply -f -`.

## 9. Interview: likely follow-up questions with answers
- **How would the Ingress know the cert expired?** It doesn't. It watches the Secret object for changes (so a renewed cert is picked up without a restart) but never checks dates. cert-manager knows because it tracks `notAfter` and renews at `renewBefore`; monitoring knows via expiry metrics or probes.
- **Why not just commit the cert to Helm?** The private key would be public (anyone can impersonate the bank), it can't be rotated without a commit, and Git history keeps it forever. Charts hold references; secrets come from a secret manager or are generated in the cluster.
- **cert-manager vs External Secrets?** cert-manager *issues and renews*. ESO only *syncs* an existing secret from a store. If a pipeline or CA team issues certs, store them in Secrets Manager/Vault and sync with ESO; the pipeline must still renew.
- **Is a Kubernetes Secret safe?** Base64 only. Enable etcd encryption (KMS), tight RBAC, no Secret read for developers in prod, audit logs on reads.
- **Renewal failed silently, why?** HTTP-01 blocked by NetworkPolicy/redirect/WAF, DNS-01 credentials expired, issuer or ACME account missing, rate limit, CA unreachable. `describe challenge` shows the reason.
- **HTTP-01 vs DNS-01?** HTTP-01 needs port 80 reachable from the internet and cannot do wildcards. DNS-01 needs DNS write access (scope the IAM role to one zone) and can do wildcards and private hosts.
- **What if the root/intermediate CA expires?** Every leaf under it fails at once. Plan CA rotation years ahead: new intermediate, overlap in the trust store, re-issue leaves, update pinned clients.
- **Where does TLS end on EKS?** ACM on the NLB/ALB (offload), or passthrough/re-encrypt to the ingress with cert-manager. Banks often re-encrypt so traffic inside the VPC is also TLS 1.2+.
- **Does renewal cause downtime?** No: the new Secret is swapped atomically and NGINX reloads gracefully. Clients with certificate pinning on the *leaf* would break, which is why you pin the public key or CA, not the leaf.
- **How do you test this in lower environments?** Short-lived certs (1 hour in cert-manager) in QA, so renewals happen all day and failures show up before production.

## Appendix: "The CA certificate expired": which certificate do you mean?
An interviewer may mean the website's own certificate, or the CA that issued it. Ask or state which, then answer. They break differently.

| Certificate | What it is | Typical lifetime | Secret? | Where it lives | What happens at expiry |
|---|---|---|---|---|---|
| **Leaf / website cert** (`netbanking.hdfc...`) | Proves the site's identity; issued *by* a CA | 90 days to 1 year (shrinking) | Certificate public, **private key secret** | Ingress Secret, or ACM on the ALB/NLB | Only that site fails. Fix: renew + swap. (This is the lab above.) |
| **Intermediate CA cert** | Signs leaf certs; sent in the chain (`fullchain.pem`) | 3 to 10 years | Public (its key is secret, in the CA's HSM) | In the served chain | Every leaf under it fails at once, even if the leaf's own dates are fine. Fix: new intermediate, re-issue leaves, serve the new chain. |
| **Root CA cert** | Trust anchor | 10 to 25 years | Public (key offline in HSM) | Browser/OS trust stores, JVM `cacerts`, container base images, app truststores | Clients stop trusting everything under it. Fix: new root, distribute to every truststore, restart apps that load it at start. |
| **Internal / private CA** (the bank's own PKI) | Signs internal TLS, mTLS, DB TLS | Years | Cert public, **CA key very secret** | Cert in a trust bundle; key in HSM / ACM Private CA / Vault PKI | Internal service-to-service calls fail with `certificate has expired`. |

Two parts people mix up:
- A **CA certificate is public information.** Clients need it to verify. It is fine in a ConfigMap, a trust bundle or a base image. What must never be in a public repo is a **private key** (leaf or CA).
- The **Ingress does not trust or verify anything about its own cert.** It just presents the chain from the Secret. A browser/app verifies that chain against *its* truststore. So "how does the Ingress behave when the CA expires?" Answer: it keeps serving, happily, and every client that checks dates rejects the connection. Pods and probes stay green.

### How the connection is verified end to end (AWS)
```
 Browser / mobile app                     truststore = public roots (OS/browser)
        |  1. TLS handshake, server sends  leaf + intermediate
        v  2. client checks: dates OK? chain reaches a trusted root? name matches?
 [ ALB / NLB ]  ---- leaf cert from ACM (auto-renew, key never exposed)
        |  3. (re-encrypt) new TLS session to the cluster
        v
 [ Ingress controller ]  ---- cert from cert-manager, issued by internal CA
        |  4. mTLS or TLS to pods (service mesh issues short-lived certs)
        v
 [ backend pod ]  truststore = bank internal root (from a trust bundle)
        |  5. TLS to the database
        v
 [ RDS ]  server cert signed by the AWS RDS CA;  app truststore must contain the RDS CA bundle
        (use sslmode=verify-full; when AWS rotates the RDS CA, clients with the old bundle fail)
```
If the root/intermediate behind **any** arrow expires, only the *verifying side* notices, and each hop has its own truststore to update. Public example of a CA event: the Let's Encrypt cross-signed root expiry on 30 Sep 2021 broke older clients; RDS CA rotations needed truststore updates on clients using `verify-full`.

### Where to keep CA material, and what banks use (ranked, my judgement)
I do not have a survey of what any particular bank does. This is the pattern I would defend, from most to least preferred:
1. **AWS ACM for public/internet-facing certs** (on ALB/NLB/CloudFront): issuance and renewal managed, key never leaves AWS. **ACM Private CA** for the internal CA, with the root key in an HSM-backed service. Mostly preferred on AWS, because nothing sensitive is in the cluster or in Git.
2. **cert-manager with an enterprise issuer** for in-cluster TLS: ACM Private CA (`aws-privateca-issuer`), Vault PKI, Venafi or ACME. Keys are generated in the cluster and rotated automatically. Distribute the CA's *public* certificate with **trust-manager** (a `Bundle` that writes a ConfigMap/Secret into chosen namespaces).
3. **A secrets manager as the source of truth, synced by External Secrets Operator** (Secrets Manager / Vault) when a separate CA team or pipeline issues the cert. Needs a renewal job + monitoring, since ESO only syncs.
4. **Service mesh** (Istio/Linkerd) for automatic, short-lived mTLS between pods, rooted in your internal CA.
5. **Sealed Secrets / SOPS** in a **private** repo: acceptable for small cases, weaker, no auto-renew.
6. **A hand-made Secret and a calendar reminder**: the anti-pattern behind most expiry outages.

Never: private keys or CA keys in a public Helm repo or in values files, in container images, in CI logs, or in a chat.
Where the **CA's public cert** goes for apps: a trust bundle ConfigMap mounted at start (and a Java truststore built from it), or the base image rebuilt by CI. Add it to the inventory with its **own** expiry alert, usually years out, which is exactly why it gets forgotten.

### Commands to check each cert in the chain
```bash
echo | openssl s_client -connect host:443 -servername host -showcerts 2>/dev/null \
  | awk '/BEGIN CERT/{n++} n{print > "chain-" n ".pem"}'
for f in chain-*.pem; do openssl x509 -in "$f" -noout -subject -enddate; done      # leaf, then intermediate(s)
echo | openssl s_client -connect host:443 -servername host 2>/dev/null | grep -E "depth|verify error"
```
`depth=0` is the leaf, `depth=1` the intermediate, higher the root. The depth at which `error 10 (certificate has expired)` appears tells you **which** certificate expired.

### 30-second answer for "the CA certificate expired"
"First I find out which certificate: the website's leaf, the intermediate, or the root, using `openssl s_client -showcerts` and checking the date at each depth. The Ingress doesn't verify anything, it keeps serving the chain it has, so pods look healthy while clients reject it. For a leaf, I renew and swap the Secret; for an intermediate or root, I re-issue the chain, serve the new intermediate and distribute the new root to every truststore, including app truststores and the RDS CA bundle. CA public certs are not secret, so they can sit in a trust bundle; private keys stay in HSM, ACM Private CA or Vault, never in a public repo. On AWS I prefer ACM at the edge, cert-manager with a private-CA issuer inside, and Secrets Manager or Vault with External Secrets where another team issues certs, with expiry alerts on every certificate including the CA."

## Clean up the lab
```bash
kubectl -n bank delete ingress bank-tls-lab
kubectl -n bank delete certificate bank-tls; kubectl -n bank delete secret bank-tls bank-tls-manual --ignore-not-found
kubectl delete clusterissuer bank-ca-issuer selfsigned; kubectl -n cert-manager delete certificate bank-ca
helm uninstall cert-manager -n cert-manager        # optional; keep it if you want to practise more
rm -rf ~/tls-lab
curl -i http://localhost/api/accounts              # prod still 200
```
