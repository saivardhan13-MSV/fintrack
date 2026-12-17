# syntax=docker/dockerfile:1

# Base image pinned by digest (multi-arch index for python:3.12-slim) so every build
# starts from byte-identical layers. Bump deliberately: update the tag comment and digest.
ARG PYTHON_IMAGE=python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016

# ---------- builder: resolve and install dependencies into an isolated venv ----------
FROM ${PYTHON_IMAGE} AS builder

ENV PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    VIRTUAL_ENV=/opt/venv
ENV PATH="${VIRTUAL_ENV}/bin:${PATH}"

RUN python -m venv "${VIRTUAL_ENV}"

# Dependencies first so this layer is cached across code-only changes.
COPY requirements.txt /tmp/requirements.txt
RUN pip install -r /tmp/requirements.txt

# ---------- runtime: only the interpreter, the venv and the app code ----------
FROM ${PYTHON_IMAGE} AS runtime

ARG APP_UID=10001

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    VIRTUAL_ENV=/opt/venv \
    PATH="/opt/venv/bin:${PATH}" \
    FINTRACK_DATABASE_URL=sqlite:////app/data/fintrack.db

# Fixed numeric UID so Kubernetes `runAsNonRoot` can verify it without /etc/passwd.
RUN useradd --uid "${APP_UID}" --no-create-home --shell /usr/sbin/nologin appuser \
    && mkdir -p /app/data \
    && chown "${APP_UID}:${APP_UID}" /app/data

WORKDIR /app

COPY --from=builder /opt/venv /opt/venv
COPY fintrack ./fintrack
COPY scripts ./scripts

USER ${APP_UID}

EXPOSE 8000
HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
    CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://localhost:8000/health', timeout=2)"]

CMD ["uvicorn", "fintrack.main:create_app", "--factory", "--host", "0.0.0.0", "--port", "8000"]
