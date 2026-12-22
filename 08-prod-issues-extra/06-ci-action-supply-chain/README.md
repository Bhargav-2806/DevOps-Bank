# Extra 06: A trusted GitHub Action turns malicious and prints your CI secrets (tj-actions, March 2025)

> **Source (real incident).** CISA alert: [Supply chain compromise of a third-party GitHub Action, CVE-2025-30066](https://www.cisa.gov/news-events/alerts/2025/03/18/supply-chain-compromise-third-party-github-action-cve-2025-30066); [Palo Alto Unit 42](https://unit42.paloaltonetworks.com/?p=138681); [Aqua](https://www.aquasec.com/blog/github-action-tj-actions-changed-files-compromised/).
> **Tools.** Open source: Dependabot/Renovate, `pin-github-action`, StepSecurity Harden-Runner, Sigstore cosign, OIDC. Banks: **pinned commit SHAs**, internal allow-list of actions, self-hosted runners with no outbound internet by default, **OIDC to AWS instead of stored keys**. Interview line: "A tag is a pointer someone can move; a commit SHA is not."
> **Local vs EKS.** Our project has no CI yet (planned with GitHub Actions + AWS). This is the design to apply from day one.

## 1. What users saw
Nothing visible. In public repos the CI logs quietly contained secrets. CISA: between **12 and 15 March 2025**, the action `tj-actions/changed-files` (used by thousands of repos) was modified so that workflows leaked **access keys, GitHub tokens, npm tokens and private RSA keys** into build logs. It was linked to an earlier compromise of `reviewdog/action-setup` on 11 March. CISA put both in its Known Exploited Vulnerabilities list.

## 2. How it happened
The attacker changed the action's code and **moved existing version tags** to the bad commit. Anyone using `uses: tj-actions/changed-files@v45` automatically ran the new code on the next build. The code read the runner's memory for secrets and printed them (double base64 encoded) to the public log.

## 3. Investigate (what you would run)
```bash
grep -rn "uses:" .github/workflows | grep -v "@[0-9a-f]\{40\}"      # actions NOT pinned to a SHA
gh run list --workflow ci.yml --created 2025-03-12..2025-03-15      # runs in the bad window
gh run view <id> --log | grep -E "[A-Za-z0-9+/=]{80,}"               # long base64 blobs in log
aws cloudtrail lookup-events --lookup-attributes AttributeKey=AccessKeyId,AttributeValue=<key>   # was the key used elsewhere?
```

## 4. Root cause
Trusting a **mutable tag** of a third-party action with access to deploy secrets. Long-lived cloud keys stored as repo secrets made the leak valuable.

## 5. Fix
Per CISA: find workflows that ran in the window, treat every secret they touched as stolen and **rotate it**, update to the fixed version (`v46.0.1` or later), then remove the action if it isn't essential.

## 6. Prevention (bank view)
- Pin every action to a **full commit SHA** (comment the version), let Renovate bump it by PR with review.
- Allow-list actions at org level (GitHub settings); mirror critical ones into the bank's own org.
- No stored AWS keys: **OIDC** role with a trust policy restricted to repo + branch/environment, 1-hour sessions.
- `permissions: contents: read` by default; secrets only on protected **environments** that need approval for prod.
- Build runners with egress allow-list so a malicious step cannot send data out; Harden-Runner style monitoring.
- Separate build (no secrets) from deploy (secrets) jobs.

## 7. Interview: 30-second answer
"In March 2025 the popular tj-actions/changed-files action was compromised and its tags were moved to a commit that dumped CI secrets into logs. If workflows use tags, they run attacker code automatically. So I pin actions to commit SHAs, bump them via reviewed Renovate PRs, use OIDC instead of stored AWS keys, give jobs minimal permissions, and run deploy jobs only in protected environments. If it happens, I assume the secrets are stolen and rotate them."

## 8. Interview: commands/snippets to show
```yaml
permissions:
  id-token: write      # OIDC to AWS
  contents: read
steps:
  - uses: actions/checkout@<40-char-sha>   # v4.x.x
  - uses: aws-actions/configure-aws-credentials@<40-char-sha>
    with: { role-to-assume: arn:aws:iam::<acct>:role/gha-bank-deploy, aws-region: ap-south-1 }
```
```json
"Condition": {"StringEquals": {"token.actions.githubusercontent.com:sub": "repo:bank-org/devops-bank:environment:prod",
                               "token.actions.githubusercontent.com:aud": "sts.amazonaws.com"}}
```

## 9. Likely follow-ups
- **Why not just use a version tag?** Tags can be moved or re-pointed; only a SHA is immutable.
- **Does OIDC fully solve it?** It removes long-lived keys but a malicious step can still use the 1-hour token while the job runs, so also limit the role's permissions and use environments with approvals.
- **First 30 minutes of response?** Identify affected runs, rotate secrets, review CloudTrail for use of those keys, block the action org-wide, tell security/compliance.
