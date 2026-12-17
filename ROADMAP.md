# Roadmap

FinTrack is evolving from a tested application into a platform project that exercises the work of
DevOps, Cloud, SRE and Platform engineering roles. Each phase ships as its own pull request with
docs and, where a real choice was made, an ADR. **Only Phase 1 is implemented.** Phases 2–5 are
plans, not completed work.

| Phase | Theme | Status |
|---|---|---|
| 1 | Secure delivery pipeline | ✅ Done (GitHub Actions path run end to end; Jenkins path written, not yet run). See [docs/ci-cd.md](docs/ci-cd.md#verification-status) |
| 2 | AWS infrastructure with Terraform (EKS) | Planned |
| 3 | Kubernetes and platform engineering | Planned |
| 4 | Site reliability engineering | Planned |
| 5 | Linux and Ansible | Planned |

## Capabilities by role

What each phase is meant to demonstrate. Only the Phase 1 column describes work that exists today.

| Role | Phase 1 (done) | Phases 2–5 (planned) |
|---|---|---|
| **DevOps Engineer (mid-level)** | CI/CD in GitHub Actions and Jenkins, container build, quality and security gates, artifact publishing | Terraform modules, GitOps delivery, Ansible automation |
| **Senior DevOps Engineer** | Supply-chain controls (SHA-pinned actions, digest-pinned base, SBOM, scan gate), keyless CI auth, ADRs, documented trade-offs | Drift detection, cost controls, reusable templates, deployment verification and rollback |
| **Cloud Engineer** | IAM OIDC federation, least-privilege role and policy, ECR with immutable tags and lifecycle | VPC, EKS, RDS, ALB, remote state, cost estimation and cleanup |
| **Site Reliability Engineer** | Health checks, debugging real failures from CloudTrail | SLIs/SLOs, error budgets, burn-rate alerts, k6 load tests, failure testing, recovery-time measurement, runbooks, postmortems |
| **Platform Engineer** | One pipeline definition shared by every change | Reusable Helm templates, self-service onboarding (Makefile/CLI), Argo CD |

## Phase 1: Secure delivery pipeline ✅

- Multi-stage, digest-pinned, non-root Docker image with `.dockerignore`
- GitHub Actions: test matrix, hadolint, cached Buildx build, Trivy gate + SARIF, Syft SBOM,
  OIDC-authenticated push to ECR on `main`, least-privilege permissions, concurrency control
- Matching Jenkins stages, with a Jenkins AWS identity independent of GitHub's (EC2 instance
  profile by default)
- [CI/CD docs](docs/ci-cd.md), including SARIF prerequisites and a tested-vs-untested breakdown, and
  [ADR 0001](docs/adr/0001-oidc-for-ci-aws-auth.md)

**Outcome (verified for GitHub Actions):** every merge to `main` builds, scans and pushes the image
to Amazon ECR (`fintrack:<git-sha>`, 73,274,111 bytes compressed as reported by ECR) with no
manual steps and no stored AWS keys. Three such images were published on 2026-12-17.

**Issues found on the first publish, both diagnosed from CloudTrail:**

- *OIDC `AccessDenied`*: GitHub's `sub` claim embeds immutable owner and repository IDs
  (`repo:<owner>@<id>/<repo>@<id>:ref:...`), so the name-only trust condition never matched.
  The fix binds the role to the IDs, which also blocks repo-jacking.
- *Push denied after every layer uploaded*: `docker push` reads the manifest first, which needs
  `ecr:BatchGetImage`. The policy now grants exactly that one action, scoped to the repository.

**Open findings from ECR scan-on-push** (image `6ba96a2`): 2 CRITICAL, 17 HIGH, 16 MEDIUM, 3 LOW,
all in Debian base-image packages:
- **CRITICAL:** both are in perl's `Module::Load`. The app never runs perl. They had no fixed Debian
  package at scan time, which is why the `ignore-unfixed` Trivy gate passed.
- **HIGH:** these include openssl and glibc, which Python itself uses. They are not reachability-
  analysed and are not gated, which is a deliberate policy choice documented in
  [docs/ci-cd.md](docs/ci-cd.md#trade-offs).

**Phase 1 follow-ups** (known gaps, not done):

- Run the Jenkins pipeline on a real controller and agent, and create its IAM identity
- Add a Syft SBOM stage to Jenkins (GitHub Actions has one; Jenkins does not)
- Measure the image size against the pre-change single-stage image (never measured)
- Start the image and verify `HEALTHCHECK`, UID 10001 and the writable `/app/data` at runtime
- Distroless or Chainguard runtime image, to remove most base-image CVEs
- Lock Python dependencies with hashes, for fully reproducible builds
- Dependabot or Renovate for action SHAs, the base-image digest and Python dependencies

## Phase 2: AWS infrastructure (Terraform)

Goal: the whole environment is reproducible from code, reviewed as a plan before any change, kept
in sync with reality, and cheap to tear down.

- **Target architecture: Amazon EKS.** It is the foundation for the Kubernetes and GitOps work in
  Phase 3. Managed node group (or Fargate profiles), IRSA / EKS Pod Identity for workload IAM.
- **Reusable Terraform modules:** `network` (VPC across two AZs, public/private subnets, NAT, VPC
  endpoints for ECR, S3 and CloudWatch Logs), `eks`, `rds` (PostgreSQL in private subnets,
  credentials in Secrets Manager), `ecr`, `iam-ci` (the Phase 1 OIDC provider and roles, moved into
  code). Versioned, documented inputs and outputs, examples per module.
- **Environments:** `dev` and `prod` root modules composing the same modules with different inputs
  and separate state.
- **Remote state:** S3 backend (versioned, encrypted, public access blocked) with native S3 state
  locking.
- **Least-privilege IAM:** separate plan (read-only) and apply roles for CI via OIDC, scoped by branch
  and environment. Workload roles per service account. No wildcard actions outside documented
  exceptions. IAM Access Analyzer used to check policies.
- **Policy as code:** Checkov (and `tflint`) in CI, failing on high-severity misconfigurations.
- **Plan as PR comment:** `fmt` / `validate` / `plan` on every PR. `apply` only from `main`,
  behind a GitHub environment with required reviewers.
- **Automated drift detection:** a scheduled workflow runs `terraform plan -detailed-exitcode` per
  environment and opens or updates an issue (or alerts) when real infrastructure differs from code.
- **Cost estimation:** Infracost on every PR, posting the monthly cost delta next to the plan.
- **Cleanup automation:** `make destroy ENV=dev`, a scheduled teardown of idle `dev` stacks, and
  mandatory `project` / `env` / `owner` tags so leftovers are easy to find. An AWS Budgets alert
  catches anything missed.

## Phase 3: Kubernetes and platform engineering

- **Helm chart** for FinTrack: Deployment, Service, Ingress, ConfigMap, PodDisruptionBudget.
- **Health probes and resource limits:** liveness/readiness on `/health`, startup probe, CPU and
  memory requests and limits, `runAsNonRoot` with UID 10001, read-only root filesystem.
- **Horizontal Pod Autoscaler** on CPU (and request rate once Phase 4 metrics exist).
- **GitOps continuous delivery with Argo CD:** CI only bumps the image tag (git SHA) in a GitOps
  directory or repository. Argo CD reconciles the cluster. Automated sync for `dev`, manual sync
  for `prod`.
- **Deployment verification and rollback:** post-sync smoke tests and health gates (Argo CD hooks
  or Argo Rollouts analysis). Automatic rollback on failed checks; manual rollback is a
  `git revert`.
- **Reusable application deployment templates:** a generic service chart (or library chart) that
  any app can use with a small values file.
- **Self-service onboarding:** `make onboard APP=<name>` (or a small CLI) scaffolds the values file,
  Argo CD `Application`, namespace and ECR repository for a new service.
- Secrets via External Secrets Operator backed by AWS Secrets Manager.

## Phase 4: Site reliability engineering

- **Prometheus, Grafana and Alertmanager** (kube-prometheus-stack). FinTrack exposes `/metrics`
  with request rate, errors and latency histograms per route, DB pool usage and CSV import
  counters.
- **SLIs, SLOs and error budgets:** for example 99.5% of requests succeed and 95% complete in
  under 300 ms over 28 days. Error-budget policy written down.
- **Burn-rate alerting:** multi-window, multi-burn-rate alerts on the SLOs, routed by Alertmanager.
- **Grafana dashboards** committed as JSON and provisioned, not click-built.
- **Load testing with k6:** scripted scenarios (login, dashboard, CSV import), thresholds tied to
  the SLOs, run in CI against `dev`.
- **Controlled failure testing:** kill pods, fail the database connection, inject latency.
  Observe alerts and autoscaling.
- **Recovery time measurement:** record detection and recovery time for each experiment, against a
  stated target.
- **Incident runbooks** for every alert (meaning, checks, mitigation), plus a **blameless
  postmortem** written from a game-day exercise.

## Phase 5: Linux and Ansible

- **Automated Jenkins host configuration:** roles that provision the Jenkins controller and
  Docker-capable agents (the setup Phase 1 documents by hand), including the AWS CLI and the
  instance-profile-based ECR access.
- **Linux security hardening:** SSH configuration, firewall, unattended security upgrades,
  auditd, time sync, least-privilege service users.
- **Package and service management:** pinned packages, systemd units and handlers, log rotation.
- **Idempotent Ansible playbooks:** a second run reports zero changes. Checked with `ansible-lint`
  and Molecule tests in CI. Inventories per environment, secrets in Ansible Vault.
