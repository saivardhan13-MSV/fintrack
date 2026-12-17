# FinTrack — Personal Finance & Subscription Tracker

[![CI](https://github.com/saivardhan13-MSV/fintrack/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/saivardhan13-MSV/fintrack/actions/workflows/ci.yml)
![Python 3.11 | 3.12](https://img.shields.io/badge/python-3.11%20%7C%203.12-blue)
![Coverage gate](https://img.shields.io/badge/coverage%20gate-90%25-brightgreen)
![Image scan](https://img.shields.io/badge/image%20scan-Trivy-informational)

A Python web application with an interactive dashboard and REST API for managing income,
expenses, monthly budgets and recurring bills. It
**automatically discovers subscriptions hidden in your bank statements**, forecasts
renewals, flags price increases and warns before you overspend.

**🔗 Live demo: [fintrack-ub62.onrender.com](https://fintrack-ub62.onrender.com)**: click
**Use demo account** to sign in. (Free hosting: the first visit after a quiet period can
take up to a minute to wake the server.)

**Stack:** Python 3.12 · FastAPI · SQLAlchemy 2.0 · PostgreSQL / SQLite · Pydantic v2 ·
JWT auth · Chart.js dashboard · pytest (58 tests, 98% coverage) · Git · GitHub Actions ·
Jenkinsfile · Docker · ruff · mypy

**Delivery:** GitHub Actions · Jenkinsfile · multi-stage Docker · hadolint · Trivy · Syft SBOM ·
GitHub OIDC → AWS IAM · Amazon ECR

---

## Infrastructure & Delivery

GitHub Actions and a matching `Jenkinsfile` define the same gates. Only an image that passes all of
them, from `main`, is published to Amazon ECR. CI authenticates to AWS with **GitHub OIDC**,
so no AWS keys are stored in GitHub. The GitHub Actions path has been run end to end: every merge to
`main` publishes `fintrack:<git-sha>` to ECR automatically. The Jenkins pipeline has not been run
against a Jenkins server yet. [What is tested vs. what needs setup](docs/ci-cd.md#verification-status).

```mermaid
flowchart LR
    push([push / PR]) --> test["ruff · mypy · pytest<br/>3.11 + 3.12, ≥90% cov"]
    push --> lint[hadolint]
    test & lint --> build["Buildx build<br/>GHA layer cache"]
    build --> scan["Trivy<br/>SARIF → Security tab"]
    scan --> gate{"fixable<br/>CRITICAL?"}
    gate -- yes --> fail([fail])
    gate -- no --> sbom[Syft SBOM]
    sbom --> main{main?}
    main -- yes --> ecr["OIDC → STS<br/>push ECR :git-sha"]
    main -- no --> done([done])
```

| Piece | Where | Highlights |
|---|---|---|
| Container image | [`Dockerfile`](Dockerfile) | Multi-stage (builder venv → slim runtime), base image pinned by digest, non-root UID 10001, `HEALTHCHECK` |
| GitHub Actions | [`.github/workflows/ci.yml`](.github/workflows/ci.yml) | Test matrix, hadolint, cached build, Trivy gate + SARIF, SBOM, OIDC push to ECR; least-privilege `permissions`, concurrency control, SHA-pinned actions |
| Jenkins | [`Jenkinsfile`](Jenkinsfile) | Same stages for self-hosted CI; ECR push on `main` with its own AWS identity (EC2 instance profile, key fallback). *Not yet run on a Jenkins server* |
| Pipeline docs | [`docs/ci-cd.md`](docs/ci-cd.md) | Diagram, AWS/GitHub setup steps, trade-offs |
| Decisions | [`docs/adr/`](docs/adr/0001-oidc-for-ci-aws-auth.md) | ADR 0001: OIDC instead of access keys |
| What's next | [`ROADMAP.md`](ROADMAP.md) | Terraform on AWS, Helm + Argo CD, observability, Ansible |

---

## Features

| Area | What it does |
|---|---|
| **Dashboard** | Web page at `/`: monthly income, expenses, remaining balance, savings rate, spending-by-category chart, budget usage bars, 6-month income vs. expense chart, upcoming bills, add/delete transactions, CSV upload, one-click subscription scan |
| **Auth** | Registration, OAuth2 password flow issuing JWTs, salted PBKDF2-SHA256 hashing, constant-time compare |
| **Transactions** | CRUD, filtering (date range, kind, category, merchant), pagination, merchant-name normalization |
| **CSV import** | Bulk-load bank statements; **idempotent** (re-uploading inserts nothing), partial success with per-row error reports |
| **Subscription detection** | Finds recurring charges (weekly / monthly / quarterly / yearly) with a confidence score, predicts next renewal, flags price changes, ignores cancelled plans |
| **Subscriptions** | Track plans, normalize all billing cycles to monthly cost, upcoming-renewal calendar with total due |
| **Budgets** | Monthly per-category limits with `ok` / `at_risk` / `warning` / `exceeded` status and month-end spend projection |
| **Analytics** | Monthly income/expense trend with month-over-month change, category share of spend, ranked top merchants: raw SQL with CTEs and window functions |
| **Ops** | `/health` probe, request-ID propagation, structured latency logging, Docker + Compose, GitHub Actions pipeline (tests → Dockerfile lint → image scan → SBOM → ECR) and a matching Jenkinsfile |

## Architecture

```
   Dashboard (HTML + JS + Chart.js, served at /)
                 │
            HTTP (JSON)                          
                 │                               
   ┌─────────────▼──────────────┐   routers/   — validation, auth, HTTP status codes
   │  FastAPI routers + deps    │                (thin: no business logic)
   └─────────────┬──────────────┘
   ┌─────────────▼──────────────┐   services/  — business rules, transactions, SQL
   │  Service layer             │   recurrence.py is pure (no DB) → unit-testable
   └─────────────┬──────────────┘
   ┌─────────────▼──────────────┐   models.py  — SQLAlchemy ORM, constraints, indexes
   │  SQLAlchemy 2.0 ORM        │
   └─────────────┬──────────────┘
          PostgreSQL / SQLite
```

```
fintrack/
├── main.py            app factory, middleware, router wiring
├── config.py          12-factor settings from environment variables
├── models.py          users, categories, transactions, subscriptions, budgets
├── schemas.py         request/response contracts (Pydantic)
├── security.py        password hashing + JWT
├── deps.py            DI: DB session per request, current user, injectable clock
├── money.py / dates.py / merchants.py   domain utilities
├── routers/           auth, categories, transactions, subscriptions, budgets, reports
├── static/            dashboard page (index.html, app.js, styles.css)
└── services/          business logic + recurrence-detection algorithm + SQL analytics
tests/                 unit tests + API integration tests (in-memory DB per test)
scripts/seed_demo.py   generates a realistic year of bank data for demos
```

## Engineering decisions

1. **Money as integer cents.** Floats can't represent 0.10 exactly; all arithmetic is
   integer cents, and the API returns exact decimal strings (`"15.49"`).
2. **Recurrence detection algorithm (O(n log n)).** Group charges by normalized merchant,
   sort by date, take the **median** gap between charges (robust to one late payment,
   unlike the mean), map it to a billing cycle, then score
   `confidence = 0.6 × schedule regularity + 0.4 × amount stability`. Series that stopped
   charging are treated as cancelled. See [`services/recurrence.py`](fintrack/services/recurrence.py).
3. **Idempotent imports.** Each CSV row gets a SHA-256 content key backed by a
   `UNIQUE(user_id, dedupe_key)` constraint. The key includes the row's occurrence count
   within the file, so two identical coffees on the same day are both kept, but
   re-uploading the same file is a no-op. Existing-key lookups are chunked to respect
   database bound-parameter limits.
4. **Drift-free date math.** Renewals are computed as *anchor + n cycles*, never by
   repeatedly adding a month, so Jan 31 → Feb 28 → **Mar 31** (not Mar 28).
5. **Multi-tenant isolation.** Every query is scoped by `user_id`. Another user's resource
   returns **404, not 403**, so ids can't be probed.
6. **Query performance.** Composite indexes on `(user_id, occurred_on)` and
   `(user_id, merchant)` match the hot query paths; `selectinload` removes N+1 queries;
   budget status uses one `GROUP BY` instead of a query per budget.
7. **SQL analytics.** `LAG()` for month-over-month change, `SUM(SUM(x)) OVER ()` for share
   of total, `RANK()` for ties, all parameterized (no SQL injection) and portable across
   SQLite and PostgreSQL.
8. **Testability.** The app factory gives each test its own in-memory database, and "today"
   is an injected dependency, so date-based logic is deterministic.
9. **REST semantics.** `PUT` budgets is an idempotent upsert; `GET /upcoming` rolls stale
   renewal dates forward in memory instead of writing during a read.

## Quick start

```bash
python -m venv .venv
```
```bash
.venv\Scripts\activate        # Windows  (macOS/Linux: source .venv/bin/activate)
```
```bash
pip install -r requirements-dev.txt
```
```bash
python -m scripts.seed_demo
```
```bash
uvicorn fintrack.main:create_app --factory --reload
```

Open **http://localhost:8000** for the dashboard and sign in as
`demo@fintrack.dev` / `demo-password-123`.

To explore the API directly, open **http://localhost:8000/docs**, click **Authorize**,
log in with the same account, and try:

- `POST /api/v1/subscriptions/detect`: finds Netflix, Spotify, iCloud and Adobe (plus
  rent and utilities as recurring bills), and skips the Hulu plan that stopped charging
  and the irregular grocery and dining spend
- `GET /api/v1/subscriptions/upcoming?days=30`
- `GET /api/v1/budgets/status`
- `GET /api/v1/reports/monthly-trend`

### Deploy for free on Render

[`render.yaml`](render.yaml) deploys the app as a free Render web service: in the Render
dashboard choose **New → Blueprint** and select this repository. Every push to `main`
redeploys automatically. The free plan resets its disk on restart, so the hosted demo
recreates the demo account at startup (`FINTRACK_SEED_DEMO=true`) and sleeps after
15 minutes idle (the first visit afterwards takes up to a minute to wake it).

### With Docker (PostgreSQL)

```bash
docker compose up --build
```

### Tests and quality checks

```bash
pytest
```
```bash
ruff check . && mypy fintrack
```

## CI/CD

Both [`.github/workflows/ci.yml`](.github/workflows/ci.yml) and the [`Jenkinsfile`](Jenkinsfile)
define: install → ruff → mypy → pytest (JUnit, 90% coverage gate) → hadolint → Docker build →
Trivy scan → push to ECR on `main`. GitHub Actions also produces an SBOM and uploads scan
results to the Security tab. Each pipeline authenticates to AWS with its own identity: GitHub
OIDC for Actions, an EC2 instance profile for Jenkins. Setup steps, SARIF prerequisites and a
tested-vs-untested breakdown are in [`docs/ci-cd.md`](docs/ci-cd.md).

## API overview

| Method | Path | Description |
|---|---|---|
| POST | `/api/v1/auth/register` | Create account |
| POST | `/api/v1/auth/token` | Log in (OAuth2 form) → JWT |
| GET | `/api/v1/auth/me` | Current user |
| GET/POST | `/api/v1/categories` | List / create categories |
| GET/POST | `/api/v1/transactions` | Filtered, paginated list / create |
| GET/PATCH/DELETE | `/api/v1/transactions/{id}` | Read / update / delete |
| POST | `/api/v1/transactions/import` | Upload CSV statement |
| GET/POST | `/api/v1/subscriptions` | List (filter by status) / create |
| GET/PATCH/DELETE | `/api/v1/subscriptions/{id}` | Read / update / delete |
| GET | `/api/v1/subscriptions/upcoming?days=30` | Renewal calendar + total due |
| GET | `/api/v1/subscriptions/summary` | Monthly/annual cost, breakdown by cycle |
| POST | `/api/v1/subscriptions/detect?apply=true` | Detect recurring charges (optionally track them) |
| GET/PUT | `/api/v1/budgets` | List / upsert category budget |
| GET | `/api/v1/budgets/status?month=YYYY-MM` | Spend vs. limit with projection |
| DELETE | `/api/v1/budgets/{id}` | Remove a budget |
| GET | `/api/v1/reports/dashboard?month=YYYY-MM` | Everything the dashboard shows, in one call |
| GET | `/api/v1/reports/monthly-trend` | Income, expenses, net, MoM change |
| GET | `/api/v1/reports/category-breakdown` | Spend and % share per category |
| GET | `/api/v1/reports/top-merchants` | Ranked merchants by spend |
| GET | `/health` | Liveness + DB connectivity |

## Possible extensions

Alembic migrations · Redis caching for reports · rate limiting · refresh tokens ·
background job for renewal reminder emails · user-facing alerts by email.
Infrastructure and operations work is planned in [`ROADMAP.md`](ROADMAP.md).
