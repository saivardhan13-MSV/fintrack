# CI/CD pipeline

FinTrack ships through two equivalent pipelines: **GitHub Actions** (`.github/workflows/ci.yml`,
the primary path) and **Jenkins** (`Jenkinsfile`, for self-hosted environments). Both run the
same gates in the same order, and both push the image to Amazon ECR **only from `main`**.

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

| Item | Kind | Purpose |
|---|---|---|
| `aws-ecr-push` | AWS credentials | IAM principal with `ecr-push-policy.json` |
| `aws-account-id` | Secret text | 12-digit account ID for the registry hostname |
| `AWS_REGION`, `ECR_REPOSITORY` | env (in `Jenkinsfile`) | override per folder if needed |

Jenkins cannot use GitHub's OIDC tokens. The keyless equivalent is running the agent on EC2 with an
**instance profile** carrying the same push policy, then removing the `withCredentials` wrapper.
The agent needs Docker (socket access for the hadolint and Trivy containers) and the AWS CLI v2.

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
virtualenv and the app code: no pip cache and no build tooling. That means a smaller download
and fewer packages for Trivy to flag. The digest pin makes builds reproducible. The trade-off is
that base-image security patches arrive only when the digest is bumped deliberately.
