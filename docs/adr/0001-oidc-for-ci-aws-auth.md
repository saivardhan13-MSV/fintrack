# ADR 0001: Authenticate CI to AWS with GitHub OIDC, not access keys

- **Status:** Accepted
- **Date:** 2026-12-17
- **Scope:** GitHub Actions `publish` job (push to Amazon ECR)

## Context

On every merge to `main`, the pipeline has to push a container image to Amazon ECR. That needs AWS
credentials inside a GitHub Actions job. There are two common ways to provide them:

1. Create an IAM user and store its **access key ID and secret** as GitHub repository secrets.
2. Use GitHub's **OpenID Connect (OIDC)** provider. The job requests a signed, short-lived JWT
   describing itself (repository, ref, workflow), and AWS STS exchanges that token for temporary
   role credentials via `AssumeRoleWithWebIdentity`.

Forces at play:

- Static keys are valid until someone rotates them. Many leaks come from them: logs, forks,
  compromised third-party actions, or a developer copying the key locally.
- Rotation is manual toil, and it is often skipped.
- The credential should be usable **only** by this repository and **only** from `main`. Pull
  requests, including ones from forks, must never be able to push images.
- The setup must be explainable and reproducible (it moves into Terraform in Phase 2).

## Decision

Use GitHub OIDC with a dedicated IAM role, `fintrack-github-ecr-push`:

- The trust policy requires `aud = sts.amazonaws.com`, and requires `sub` to **equal**
  `repo:saivardhan13-MSV@241673472/fintrack@1437563666:ref:refs/heads/main`
  (`StringEquals`, no wildcards). The owner and repository IDs are immutable, so a
  repository deleted and re-created under the same name cannot inherit this trust.
- The permission policy allows only the ECR push actions on the single `fintrack` repository, plus
  the unscopable `ecr:GetAuthorizationToken`.
- Session duration is at most one hour.
- In the workflow, only the `publish` job has `id-token: write`, and that job runs only on a push to
  `main`.
- The role ARN is a repository **variable**, not a secret: it identifies the role but grants
  nothing by itself.

## Consequences

**Positive**

- There are no long-lived AWS credentials anywhere in GitHub, so there is nothing to leak or rotate.
- Credentials expire within an hour and are bound to repository + branch. A token stolen from a PR
  run cannot assume the role, because its `sub` is `...:pull_request`.
- CloudTrail records a role session named `fintrack-ci-<run_id>`, which ties every AWS action back
  to a specific workflow run.
- Least privilege is enforced in two places: GitHub (job-level `permissions`) and AWS (trust and
  permission policies).

**Negative / risks**

- One-time IAM setup (OIDC provider, role, policies) is more involved than pasting two secrets.
- It depends on GitHub's OIDC issuer being available. If it is down, publishing pauses, but tests
  and scans still run.
- The `sub` claim format matters. GitHub's subject now embeds owner and repository IDs; a
  policy written with the name-only form fails to match (this happened on the first publish run
  and was diagnosed from the CloudTrail `AssumeRoleWithWebIdentity` event). Adding a GitHub `environment:` to the job changes `sub` to
  `repo:<owner>@<owner-id>/<repo>@<repo-id>:environment:<name>`, which **would break** the branch-scoped trust policy
  until it is updated. This is a deliberate trade-off for now. Moving to environment-scoped trust
  (with required reviewers) is a natural next step once there is a production deployment to gate.
- Jenkins cannot use GitHub's tokens, and must not share this role. It gets its own principal:
  an EC2 instance profile by default (keyless), or a dedicated IAM user's keys as an opt-in
  fallback. That keeps the two pipelines independently auditable and revocable. Not yet set up;
  see `docs/ci-cd.md`.

## Alternatives considered

| Option | Why not |
|---|---|
| IAM user access keys in GitHub secrets | Long-lived, manual rotation, usable from anywhere if leaked |
| Self-hosted runner on EC2 with an instance profile | Removes keys too, but adds a fleet to patch and secure; the runner becomes a high-value target |
| Wildcard `sub` (e.g. `repo:saivardhan13-MSV@241673472/fintrack@1437563666:*`) | Lets PR and feature-branch runs assume the publish role |
