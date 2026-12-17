# Roadmap

FinTrack is evolving from a tested application into a production-style platform project. Each
phase ships as its own pull request with docs and, where a real choice was made, an ADR.

| Phase | Theme | Status |
|---|---|---|
| 1 | Secure delivery pipeline | ✅ Done: see [docs/ci-cd.md](docs/ci-cd.md) |
| 2 | Terraform on AWS | Planned |
| 3 | Helm + Argo CD (GitOps) | Planned |
| 4 | Observability and operations | Planned |
| 5 | Ansible host automation | Planned |

## Phase 1: Secure delivery pipeline ✅

- Multi-stage, digest-pinned, non-root Docker image with `.dockerignore`
- GitHub Actions: test matrix, hadolint, cached Buildx build, Trivy gate + SARIF, Syft SBOM,
  OIDC-authenticated push to ECR on `main`, least-privilege permissions, concurrency control
- Matching Jenkins stages
- [CI/CD docs](docs/ci-cd.md) and [ADR 0001](docs/adr/0001-oidc-for-ci-aws-auth.md)

**Outcome (verified):** every merge to `main` builds, scans and pushes the image to Amazon ECR
(`fintrack:<git-sha>`, about 73 MB compressed) with no manual steps and no stored AWS keys.

**Issues found on the first publish, both diagnosed from CloudTrail:**

- *OIDC `AccessDenied`*: GitHub's `sub` claim embeds immutable owner and repository IDs
  (`repo:<owner>@<id>/<repo>@<id>:ref:...`), so the name-only trust condition never matched.
  The fix binds the role to the IDs, which also blocks repo-jacking.
- *Push denied after every layer uploaded*: `docker push` reads the manifest first, which needs
  `ecr:BatchGetImage`. The policy now grants exactly that one action, scoped to the repository.

**Follow-up surfaced by ECR scan-on-push:** 2 CRITICAL and 17 HIGH findings, all in Debian
base-image packages (perl, openssl, glibc, util-linux) that the app never invokes and that had no
fix yet, so the `ignore-unfixed` Trivy gate let them through. They are tracked, not hidden. They
are addressed in Phase 2 by moving to a distroless base image.

## Phase 2: Terraform on AWS

Goal: the whole environment is reproducible from code, with reviewed plans before any change.

- **Remote state:** S3 backend (versioned, encrypted, public access blocked) with state locking
  (S3 native lock file, or a DynamoDB table on older Terraform versions)
- **Network:** VPC across two AZs, public subnets for the ALB, private subnets for compute and
  database, NAT, VPC endpoints for ECR, S3 and CloudWatch Logs
- **Compute:** ECS Fargate service running the ECR image (EKS is the alternative, and becomes the
  choice if Phase 3 targets Kubernetes); task role and execution role with least privilege
- **Data:** RDS PostgreSQL in private subnets, credentials in Secrets Manager injected into the
  task, automated backups, deletion protection in prod
- **Edge:** Application Load Balancer with HTTPS (ACM), health checks on `/health`
- **Bootstrap:** the GitHub OIDC provider, CI role and ECR repository from Phase 1, moved into code
- **Environments:** `dev` and `prod` as separate root modules (or workspaces) sharing versioned
  modules, with separate state files
- **Policy as code:** Checkov in CI, failing on high-severity misconfigurations
- **Workflow:** `terraform fmt` / `validate` / `plan` on every PR, with the plan posted as a PR
  comment; `apply` only from `main` behind a GitHub environment with required reviewers
- **Maintenance:** Dependabot or Renovate for action SHAs, the base-image digest and Terraform
  providers
- **Smaller attack surface:** switch the runtime stage to a distroless (or Chainguard) Python
  base image: no shell, perl or package manager, which removes most base-image CVEs

## Phase 3: Helm + Argo CD (GitOps)

- Helm chart for FinTrack: Deployment, Service, Ingress, HPA, PodDisruptionBudget, ConfigMap,
  probes on `/health`, `runAsNonRoot` with UID 10001, read-only root filesystem
- Per-environment values files (`values-dev.yaml`, `values-prod.yaml`)
- Argo CD `Application` / `ApplicationSet` watching a GitOps repo or directory; CI only updates the
  image tag (git SHA), and Argo CD reconciles the cluster
- Automated sync for dev, manual sync for prod; rollback is a `git revert`
- Secrets via External Secrets Operator backed by AWS Secrets Manager

## Phase 4: Observability and operations

- Prometheus `/metrics` endpoint: request rate, error rate and latency histograms per route (RED),
  DB pool usage, CSV import counters
- Grafana dashboard committed as JSON (provisioned, not click-built)
- Alert rules: high 5xx rate, p95 latency SLO burn, target down, DB connection saturation
- Runbook for each alert: what it means, how to check, how to mitigate
- A written blameless postmortem from a game-day exercise (for example, the database becoming
  unavailable)
- Structured JSON logs carrying the existing request ID, shipped to CloudWatch or Loki

## Phase 5: Ansible host automation

- Playbooks and roles to provision a self-hosted Jenkins controller and Docker-capable agents
  (packages, Docker, AWS CLI, users, firewall)
- Idempotent hardening baseline: SSH configuration, unattended security upgrades, time sync
- Inventory per environment, with secrets in Ansible Vault
- Lint with `ansible-lint` and test roles with Molecule in CI
