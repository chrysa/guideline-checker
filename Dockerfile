# ── Stage 1: deps — install production dependencies ───────────────────────────
# uv native: every install below comes from the committed uv.lock (UV-STANDARD).
# uv is copied to /bin, outside /usr/local/bin, so the runtime stages that copy
# /usr/local/bin from here do not ship it.
FROM python:3.14-slim AS deps

COPY --from=ghcr.io/astral-sh/uv:0.13.15-python3.14-trixie-slim /usr/local/bin/uv /bin/uv

# The build context excludes .git, so setuptools-scm cannot read the tag. The
# release/deploy passes the GitVersion tag as --build-arg VERSION=<tag> to stamp
# the real version; a plain build falls back to a deterministic dev version.
ARG VERSION=0.0.0+unknown
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    SETUPTOOLS_SCM_PRETEND_VERSION=${VERSION} \
    UV_PROJECT_ENVIRONMENT=/usr/local \
    UV_LINK_MODE=copy \
    UV_NO_CACHE=1

WORKDIR /app

COPY pyproject.toml uv.lock README.md ./
COPY guideline_checker/ ./guideline_checker/

# --inexact: the target is the system interpreter, keep what the base image ships.
RUN uv lock --check \
    && uv sync --locked --inexact --no-editable

# ── Stage 2: test — run the full test suite ───────────────────────────────────
FROM deps AS test

# The lifecycle checks inspect real git repositories, so the test image needs git.
RUN apt-get update \
    && apt-get install -y --no-install-recommends git \
    && rm -rf /var/lib/apt/lists/*

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app

# Editable install so coverage records repo-relative paths (guideline_checker/…)
# instead of site-packages paths, which SonarCloud cannot map to source files.
RUN uv sync --locked --inexact --extra dev

COPY tests/ ./tests/
# The shipped referential — tests assert against it (test_guidelines, test_declarative_detectors).
COPY guidelines/ ./guidelines/
# The fleet-scan suite also validates the shipped configuration.
COPY config/fleet-scan/ ./config/fleet-scan/
# The quality-gate script is repo machinery with its own tests (test_quality_gate).
COPY scripts/ ./scripts/

# The compose service runs as the host UID, which is unknown at build time and owns
# nothing here. Several CLI tests invoke `check` without --output, so the report
# lands in the working directory; without this they die on PermissionError. Only the
# directory entry is opened up, not its contents, and only in the throwaway test image.
RUN chmod a+w /app

CMD ["pytest", "tests", "-v", \
    "--cov=guideline_checker", \
    "--cov-report=xml:/app/coverage.xml", \
    "--cov-report=term-missing"]

# ── Stage 3: lint — ruff + mypy quality checks ────────────────────────────────
FROM test AS lint

CMD ["sh", "-c", "ruff check guideline_checker && mypy guideline_checker"]

# ── Stage 4: web — FastAPI dashboard ─────────────────────────────────────────
FROM deps AS web-deps

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app

RUN uv sync --locked --inexact --no-editable --extra web

FROM python:3.14-slim AS web

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    SCAN_ROOT=/workspace

WORKDIR /app

RUN groupadd -r appuser && useradd -r -g appuser appuser

COPY --from=web-deps /usr/local/lib/python3.14/site-packages /usr/local/lib/python3.14/site-packages
COPY --from=web-deps /usr/local/bin /usr/local/bin
COPY guideline_checker/ /app/guideline_checker/

USER appuser

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=10s --start-period=15s --retries=3 \
    CMD ["bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/8080 && printf 'GET /health HTTP/1.0\\r\\nHost: localhost\\r\\n\\r\\n' >&3 && head -n1 <&3 | grep -q ' 200 '"]

CMD ["uvicorn", "guideline_checker.web.app:app", \
    "--host", "0.0.0.0", "--port", "8080"]

# ── Stage 5: production — minimal CLI image ───────────────────────────────────
FROM python:3.14-slim AS production

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app

RUN groupadd -r appuser && useradd -r -g appuser appuser

COPY --from=deps /usr/local/lib/python3.14/site-packages /usr/local/lib/python3.14/site-packages
COPY --from=deps /usr/local/bin /usr/local/bin
COPY guideline_checker/ /app/guideline_checker/

USER appuser

ENTRYPOINT ["guideline-checker"]
CMD ["--help"]

# ── Stage 6: dev — production + test/lint/debug tooling (editable install) ─────
FROM production AS dev

COPY --from=ghcr.io/astral-sh/uv:0.13.15-python3.14-trixie-slim /usr/local/bin/uv /bin/uv

ARG VERSION=0.0.0+unknown
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    SETUPTOOLS_SCM_PRETEND_VERSION=${VERSION} \
    UV_PROJECT_ENVIRONMENT=/usr/local \
    UV_LINK_MODE=copy \
    UV_NO_CACHE=1

# Install dev/test/lint tooling as root, then drop back to the non-root user.
USER root
WORKDIR /app

COPY pyproject.toml uv.lock README.md ./
COPY tests/ ./tests/
COPY guidelines/ ./guidelines/

RUN uv sync --locked --inexact --extra dev

USER appuser

ENTRYPOINT []
CMD ["bash"]

# ── Stage 7: scan-deps — fleet-scan dependencies (the optional `scan` extra) ───
FROM deps AS scan-deps

RUN uv sync --locked --inexact --no-editable --extra scan

# ── Stage 8: scan — fleet-scan runtime (batch CLI, non-root) ──────────────────
# Read-only GitHub REST client: never clones or executes scanned repositories. The
# token comes from the environment at run time (compose passes GITHUB_TOKEN through);
# nothing secret is baked into the image.
FROM python:3.14-slim AS scan

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    HOME=/tmp

RUN groupadd -r appuser && useradd -r -g appuser appuser

COPY --from=scan-deps /usr/local/lib/python3.14/site-packages /usr/local/lib/python3.14/site-packages
COPY --from=scan-deps /usr/local/bin /usr/local/bin

# Config is bind-mounted read-only under /work/config/fleet-scan, outputs under /work/.fleet-scan.
WORKDIR /work

USER appuser

# A one-shot batch job, not a service: there is no endpoint to probe.
HEALTHCHECK NONE

ENTRYPOINT ["guideline-checker", "fleet-scan"]
CMD ["--help"]

# ── Stage 9: scan-test — fleet-scan test suite (no network: httpx MockTransport) ─
FROM scan-deps AS scan-test

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    COVERAGE_FILE=/tmp/.coverage \
    HOME=/tmp

RUN uv sync --locked --inexact --extra dev --extra scan \
    && groupadd -r appuser && useradd -r -g appuser appuser

COPY tests/__init__.py ./tests/__init__.py
COPY tests/fleet_scan/ ./tests/fleet_scan/
# The shipped configuration is tested too: it must load and keep its rule semantics.
COPY config/fleet-scan/ ./config/fleet-scan/
# The private catalog must stay git-ignored: a test reads the ignore list.
COPY .gitignore ./.gitignore

USER appuser

# addopts is reset: the repo-wide options measure the whole package against an 85% floor,
# which a scan-only run cannot meet. The scan package carries its own floor instead.
CMD ["pytest", "tests/fleet_scan", "-v", "-o", "addopts=", "-p", "no:cacheprovider", \
    "--cov=guideline_checker.fleet.scan", "--cov-report=term-missing", "--cov-fail-under=90"]
