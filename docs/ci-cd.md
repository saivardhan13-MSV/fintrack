# CI/CD pipeline

FinTrack defines two pipelines: **GitHub Actions** (`.github/workflows/ci.yml`, the primary path)
and **Jenkins** (`Jenkinsfile`, for self-hosted environments). They define the same gates in the same
order, push the image to Amazon ECR **only from `main`**, and authenticate to AWS **independently**
(see [AWS authentication](#aws-authentication-one-identity-per-pipeline)).

> GitHub Actions has run end to end against real AWS. The Jenkins pipeline is written but **has not
> been run against a Jenkins server yet**. See [Verification status](#verification-status) for
> exactly what has been tested and what still requires external setup.

```mermaid
flowchart LR
    dev([git push / pull request]) --> test & hadolint

    subgraph verify [Verify, every push and PR]
        test["Test matrix<br/>Python 3.11 / 3.12<br/>ruff · mypy · pytest ≥90% cov"]
        hadolint["hadolint<br/>Dockerfile lint"]
    end

    test & hadolint --> build

    subgraph image [Build and secure, every push and PR]
        build["Buildx build<br/>GHA layer cache"] --> trivy["Trivy scan<br/>SARIF → Security tab"]
        trivy --> gate{"Fixable<br/>CRITICAL CVE?"}
        gate -- no --> sbom["Syft SBOM<br/>SPDX JSON artifact"]
        gate -- yes --> fail([build fails])
    end

    sbom --> main{"push to<br/>main?"}
    main -- "no (PR)" --> done([done])
    main -- yes --> oidc

    subgraph publish [Publish, main only]
        oidc["GitHub OIDC token<br/>→ STS AssumeRoleWithWebIdentity"] --> ecr["docker push<br/>ECR :git-sha (immutable)"]
    end
```

## Stages

| Stage | GitHub Actions | Jenkins | Fails the build when |
|---|---|---|---|
| Lint, types, tests | `test` job (matrix 3.11 / 3.12) | Install → Lint → Type check → Test | ruff/mypy error, a failing test, coverage < 90% |
| Dockerfile lint | `hadolint` job | `Lint Dockerfile` (container) | any hadolint warning or error (`.hadolint.yaml`) |
| Build | `docker/build-push-action` + `type=gha` cache | `docker build` | build error |
| Vulnerability scan | Trivy → SARIF upload, then Trivy gate | Trivy JSON report, then Trivy gate | a CRITICAL CVE **with a fix available** |
| SBOM | Syft (`anchore/sbom-action`), SPDX JSON artifact | not in Jenkins (see Roadmap) | never |
| Publish | `publish` job, OIDC → ECR, `main` only | `Push to ECR`, `main` only | auth or push error |

The image size is printed in the GitHub Actions job summary (and in the Jenkins console) on every
build, so size regressions are visible in review.

### Design details worth knowing

- **What was scanned is what ships.** The `image` job exports the scanned image as an artifact and
  the `publish` job loads and pushes that exact image. It does not rebuild it, because a rebuild
  could pull a newer base layer or package.
- **Least privilege.** The workflow default is `contents: read`. Only `image` gets
  `security-events: write` (SARIF upload), and only `publish` gets `id-token: write`, so no other
  job can mint AWS credentials.
- **Concurrency.** One run per ref. A new push to a PR cancels the stale run. Runs on `main` are
  never cancelled, so every merged commit is published.
- **Supply chain.** Every action is pinned to a full commit SHA, and the Python base image is pinned
  by digest. Tags can be re-pointed by whoever controls the upstream repo; SHAs and digests cannot.
  The trade-off is that updates are manual (automating them with Dependabot/Renovate is on the
  [roadmap](../ROADMAP.md)).
- **Immutable tags.** Images are tagged with the 40-character git SHA in an ECR repository with tag
  immutability on. A tag maps to exactly one commit, and nobody can overwrite it. Re-running the
  publish job for an already-pushed commit therefore fails with `ImageTagAlreadyExistsException`,
  which is intended.
- **Publish is skipped, not failed, until AWS is configured.** The `publish` job runs only when the
  `AWS_ROLE_ARN` repository variable is set, so forks and fresh clones stay green.

## AWS authentication: one identity per pipeline

| | GitHub Actions | Jenkins |
|---|---|---|
| IAM principal | Role `fintrack-github-ecr-push` | Its own principal: role `fintrack-jenkins-ecr-push` (instance profile), or IAM user `fintrack-jenkins` as a fallback |
| How it authenticates | GitHub OIDC token → `sts:AssumeRoleWithWebIdentity` | EC2 instance metadata (default credential chain); fallback: access keys in a Jenkins credential |
| Who can use it | Trust policy: only this repository's `main` branch, matched by immutable IDs | Trust policy: only the EC2 service, so only instances launched with that profile |
| Credential lifetime | ≤ 1 hour, nothing stored | Instance profile: auto-rotated, nothing stored. Fallback keys: long-lived, rotate them |
| Permissions | `ecr-push-policy.json` (push to `fintrack` only) | Same policy, attached separately |

Why separate identities: the GitHub role *cannot* be used from Jenkins (its trust policy accepts only
GitHub's OIDC tokens), and even if it could, sharing it would blur the CloudTrail audit trail and
mean one revocation breaks both pipelines. Each pipeline can be revoked, audited and scoped on its
own.

## Required AWS setup

Replace `<ACCOUNT_ID>` and `<REGION>`. These are one-time steps, with the AWS CLI v2, as an admin.
(Phase 2 moves all of this into Terraform.)

### 1. GitHub OIDC identity provider (once per AWS account)

```bash
aws iam create-open-id-connect-provider \
  --url https://token.actions.githubusercontent.com \
  --client-id-list sts.amazonaws.com
```

### 2. ECR repository

```bash
aws ecr create-repository \
  --repository-name fintrack \
  --region <REGION> \
  --image-tag-mutability IMMUTABLE \
  --image-scanning-configuration scanOnPush=true \
  --encryption-configuration encryptionType=AES256

# Keep the 30 most recent images; older ones are expired automatically.
aws ecr put-lifecycle-policy --repository-name fintrack --region <REGION> \
  --lifecycle-policy-text '{"rules":[{"rulePriority":1,"description":"keep last 30",
    "selection":{"tagStatus":"any","countType":"imageCountMoreThan","countNumber":30},
    "action":{"type":"expire"}}]}'
```

### 3. IAM role for GitHub Actions

`trust-policy.json`: only workflows **from this repository, running on `main`**, can assume the role.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::<ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
          "token.actions.githubusercontent.com:sub": "repo:saivardhan13-MSV@241673472/fintrack@1437563666:ref:refs/heads/main"
        }
      }
    }
  ]
}
```

`ecr-push-policy.json`: push to this one repository, nothing else. `GetAuthorizationToken`
cannot be scoped to a resource, so it uses `*`.
`BatchGetImage` is required because `docker push` reads the manifest before writing it;
without it every layer uploads and then the push fails with `AccessDenied` on `BatchGetImage`.
The role still cannot pull layers (`GetDownloadUrlForLayer`) or delete anything.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "EcrLogin",
      "Effect": "Allow",
      "Action": "ecr:GetAuthorizationToken",
      "Resource": "*"
    },
    {
      "Sid": "PushFintrackImages",
      "Effect": "Allow",
      "Action": [
        "ecr:BatchCheckLayerAvailability",
        "ecr:BatchGetImage",
        "ecr:InitiateLayerUpload",
        "ecr:UploadLayerPart",
        "ecr:CompleteLayerUpload",
        "ecr:PutImage"
      ],
      "Resource": "arn:aws:ecr:<REGION>:<ACCOUNT_ID>:repository/fintrack"
    }
  ]
}
```

```bash
aws iam create-role --role-name fintrack-github-ecr-push \
  --assume-role-policy-document file://trust-policy.json \
  --max-session-duration 3600
aws iam put-role-policy --role-name fintrack-github-ecr-push \
  --policy-name ecr-push-fintrack \
  --policy-document file://ecr-push-policy.json
```

> **The `sub` format includes immutable IDs.** GitHub issues `sub` as
> `repo:<owner>@<owner-id>/<repo>@<repo-id>:ref:refs/heads/main`. Look up the IDs with
> `curl -s https://api.github.com/repos/<owner>/<repo> | jq '.owner.id, .id'`. A policy written
> with the name-only form (`repo:<owner>/<repo>:...`) fails with *Not authorized to perform
> sts:AssumeRoleWithWebIdentity*. The exact `sub` a run presented is visible in CloudTrail
> (`AssumeRoleWithWebIdentity` events, `userIdentity.userName`). Binding to IDs also defeats
> "repo-jacking": a repository re-created under the same name gets a new ID and cannot assume
> the role.

> Use `StringEquals` on `sub`, never a wildcard like `repo:*`. A loose `sub` lets **any** GitHub
> repository assume your role.

## Required GitHub configuration

**Settings → Secrets and variables → Actions → Variables** (these are not secrets: a role ARN is
not a credential):

| Variable | Example | Required |
|---|---|---|
| `AWS_ROLE_ARN` | `arn:aws:iam::<ACCOUNT_ID>:role/fintrack-github-ecr-push` | yes (publish is skipped without it) |
| `AWS_REGION` | `us-east-1` | yes |
| `ECR_REPOSITORY` | `fintrack` | no (defaults to `fintrack`) |

**No repository secrets are needed.** That is the point of OIDC.

## Jenkins configuration

> **Requires external setup; not yet tested.** No Jenkins server or Jenkins IAM principal exists
> for this project yet.

**Agent:** Linux with Python 3.11+, Docker (socket access, for the hadolint and Trivy containers)
and AWS CLI v2. **Plugins:** Pipeline, JUnit, Credentials Binding; CloudBees AWS Credentials only
for the key-based fallback.

**Option A (recommended): EC2 instance profile, no stored keys.**

`jenkins-trust-policy.json`:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "Service": "ec2.amazonaws.com" },
      "Action": "sts:AssumeRole"
    }
  ]
}
```

```bash
aws iam create-role --role-name fintrack-jenkins-ecr-push \
  --assume-role-policy-document file://jenkins-trust-policy.json
aws iam put-role-policy --role-name fintrack-jenkins-ecr-push \
  --policy-name ecr-push-fintrack --policy-document file://ecr-push-policy.json
aws iam create-instance-profile --instance-profile-name fintrack-jenkins-agent
aws iam add-role-to-instance-profile --instance-profile-name fintrack-jenkins-agent \
  --role-name fintrack-jenkins-ecr-push
# Attach the profile to the agent instance (launch with it, or):
aws ec2 associate-iam-instance-profile --instance-id <AGENT_INSTANCE_ID> \
  --iam-instance-profile Name=fintrack-jenkins-agent
```

Leave `AWS_CREDENTIALS_ID` empty in the `Jenkinsfile`. The AWS CLI then picks up the instance-profile
credentials automatically. Require IMDSv2 on the agent instance (`--http-tokens required`) so the
credentials cannot be fetched through a simple SSRF.

**Option B (fallback): dedicated IAM user with access keys.** Create an IAM user `fintrack-jenkins`
with only `ecr-push-policy.json`, store its keys as a Jenkins *AWS Credentials* entry, and set
`AWS_CREDENTIALS_ID` to that entry's ID. These keys are long-lived: rotate them, and never reuse
a personal or admin key.

In both cases the stage logs `aws sts get-caller-identity`, reads the account ID from STS (no
account-ID credential needed) and uses a throwaway `DOCKER_CONFIG`, so the registry token is not
left on the agent.

| Setting | Where | Default |
|---|---|---|
| `AWS_REGION`, `ECR_REPOSITORY` | `environment` block in `Jenkinsfile` | `us-east-1`, `fintrack` |
| `AWS_CREDENTIALS_ID` | `environment` block in `Jenkinsfile` | empty (instance profile) |

## GitHub code scanning (SARIF upload) prerequisites

The `Upload SARIF to GitHub Security tab` step (`github/codeql-action/upload-sarif`) needs all of:

1. **Code scanning available for the repository.** Public repositories: available at no cost.
   Private or internal repositories: requires GitHub Code Security (GitHub Advanced Security).
   Without it the upload fails.
2. **Job permissions:** `security-events: write` (to upload). On private repositories also
   `actions: read`, which lets the action read the run metadata. Both are set on the `image` job only.
3. **A token that has those permissions.** Pull requests **from forks** receive a read-only
   `GITHUB_TOKEN`, so the upload step fails there. Same-repository PRs and pushes are fine. Fork PRs
   would need the upload split into a separate `workflow_run` workflow.
4. **The SARIF file exists.** The upload runs with `if: always()`, so it still reports scan results
   when a later step fails. If Trivy itself failed before writing the file, the upload step errors
   too, which is expected.
5. A **unique `category`** (`trivy-image`) so these results don't overwrite other analyses, such as
   CodeQL, if it is added later.

Results appear under **Security → Code scanning**, filtered by tool "Trivy".

## Verification status

What has actually been run, with evidence, versus what is configured but needs external setup.
Dates are 2026-12-17.

**Tested and observed**

| Item | Evidence |
|---|---|
| Lint, mypy, tests (58 passed, 98.25% coverage, 90% gate) | Local runs before every commit, plus the CI `test` job on Python 3.11 and 3.12 |
| hadolint on the multi-stage Dockerfile | CI `Lint Dockerfile` job passed (run 50111266637 and every later run) |
| Buildx build with GHA cache | CI `Build, scan and SBOM` job passed on every run since 50111266637 |
| Trivy gate (fixable CRITICAL) | Passed: no fixable CRITICAL findings at build time |
| SARIF upload step | Step concluded `success` in runs 50111266637 and 50112547388. The Security-tab contents were not inspected through the API, which needs an authenticated token |
| Syft SBOM artifact | `sbom-<sha>.spdx.json` (≈330 KB) attached to run 50111266637 |
| OIDC → ECR push from `main` | Images `6ba96a2`, `84c2e49`, `73a4e9c` in ECR, each 73,274,111 bytes compressed (ECR-reported) |
| ECR repository settings | Tag immutability `IMMUTABLE`, scan-on-push on, AES-256, lifecycle "keep last 30" (read back with `aws ecr`) |
| Least-privilege push policy | IAM policy simulator: `BatchGetImage`/`PutImage` allowed; `GetDownloadUrlForLayer`/`DeleteRepository` implicitly denied |
| Failure diagnosis | Two real failures on the first publish (OIDC `sub` format, missing `BatchGetImage`), both found in CloudTrail and fixed |

**Not tested / requires external setup**

| Item | Status |
|---|---|
| Jenkins pipeline (all stages) | Never executed. Needs a Jenkins controller and agent as described above; the Groovy has not been validated by Jenkins |
| Jenkins AWS identity | Neither `fintrack-jenkins-ecr-push` nor `fintrack-jenkins` exists yet |
| Image size before vs. after multi-stage | **Not measured.** No container engine was available locally, and the pre-change image was never built. The CI job summary prints the current uncompressed size; no reduction figure is claimed |
| Container runtime behaviour (`HEALTHCHECK`, UID 10001, writable `/app/data`) | Not run locally; the image was built and scanned but never started |
| `docker compose` with PostgreSQL | Not run |
| Security-tab view of Trivy findings | Upload succeeded; viewing requires signing in to GitHub |

**Known open findings:** ECR basic scan-on-push reported 2 CRITICAL (perl `Module::Load`, Debian
base package), 17 HIGH, 16 MEDIUM and 3 LOW for image `6ba96a2`. These had no fixed Debian package
at scan time, which is why the `ignore-unfixed` Trivy gate passed. They are tracked in the
[roadmap](../ROADMAP.md).

## Trade-offs

**Why OIDC instead of access keys?** Access keys stored as GitHub secrets are long-lived (valid until
someone rotates them), so a leaked key works from anywhere until it is revoked. With OIDC, each
run gets STS credentials that expire within an hour, and the trust policy binds them to this
repository and branch. There is no secret to rotate, leak or exfiltrate. The cost is one-time
IAM setup and a dependency on GitHub's OIDC issuer. See
[ADR 0001](adr/0001-oidc-for-ci-aws-auth.md).

**Why fail only on fixable CRITICAL vulnerabilities?**

- A gate that fails on every HIGH/MEDIUM finding stays red most of the time, mostly on base-image
  CVEs the team cannot fix that day. People then learn to bypass it.
- Failing on fixable CRITICALs means every red build has a concrete action: bump the package or the
  base-image digest.
- Nothing is hidden. All severities go to the Security tab as SARIF, so HIGHs are still tracked and
  triaged.
- Raising the bar to `CRITICAL,HIGH` is a one-line change once the backlog is clean.

**Why `ignore-unfixed`?** A CVE with no released fix cannot be resolved by the build author, so
failing on it blocks unrelated work. It remains visible in the SARIF report.

**Why multi-stage + digest pinning?** The runtime stage contains only the interpreter, a prebuilt
virtualenv and the app code: no pip cache and no build tooling. A smaller image is the expected
benefit, but it **has not been measured** against the old single-stage image (see Verification
status). The digest pin makes the *base layer* reproducible. Python dependencies still use version
ranges in `requirements.txt`, so builds are not fully reproducible until a lock file with hashes
is added (a roadmap item). The trade-off of pinning is that base-image security patches arrive
only when the digest is bumped deliberately.
