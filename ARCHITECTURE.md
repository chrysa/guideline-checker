# Architecture — guideline-checker

> Grounded in the files present in this repository (pyproject.toml, README.md, Makefile,
> docker-compose.yml, .env.example, and the `guideline_checker/` source tree). Where docs and
> manifests disagreed, the manifests were trusted.

## Purpose

`guideline-checker` turns the coding rules already written for AI agents into an enforceable
lint pass. It reads existing instruction files (GitHub Copilot instructions,
`.github/instructions/*.instructions.md`, `CLAUDE.md`, `AGENTS.md`), extracts rules from them,
scans the source tree for violations, and produces compliance reports (HTML, JSON, Markdown,
SARIF). It runs as a CLI, a pre-commit hook, or a GitHub Action.

## Stack

- **Language:** Python `>=3.12` (classifiers list 3.12/3.13/3.14; README badge shows 3.14).
- **Packaging:** setuptools + `setuptools-scm` (version derived from git tags; `pyproject.toml`
  is the single source of truth). Console entrypoint `guideline-checker = guideline_checker.cli:main`.
- **Core deps:** `PyYAML` (YAML rule referential), `tree-sitter` + `tree-sitter-typescript` +
  `tree-sitter-javascript` (JS/TS/JSX/TSX AST detection).
- **Web dashboard deps:** `fastapi`, `uvicorn[standard]`, `ldap3`, `httpx`, `PyJWT`.
- **Tooling:** Ruff (lint + format), mypy (strict-ish: `warn_return_any`, `warn_unused_configs`),
  pytest + coverage (`--cov-fail-under=85`), Playwright for E2E, pre-commit, git-cliff (changelog).

## Layout

- `guideline_checker/` — main package.
  - `cli.py` — argparse CLI, subcommands and `main()`.
  - `checker.py` — check orchestration (`run_checks`, largest module).
  - `guidelines.py`, `loader.py`, `interpret.py` — rule loading/parsing from instruction files
    and the YAML referential; rule interpretation.
  - `scanners.py`, `scanner_source.py`, `ast_python.py`, `ast_javascript.py` — source scanning
    and AST-based detection.
  - `autofix.py`, `fixers.py` — mechanical `fix:` autofix support.
  - `baseline.py`, `config.py`, `manifest.py`, `kinds.py`, `workspace.py` — baseline adoption,
    `[tool.guideline-checker]` config, data kinds/models.
  - `linters.py` — optional external linter integration (ruff/mypy/eslint).
  - `lifecycle.py`, `proposer.py`, `rule_health.py`, `metrics.py`, `origin_audit.py` — rule
    lifecycle, proposals, health/metrics.
  - `gh_client.py`, `distribution.py`, `persist.py`, `sandbox.py`, `init_cmd.py`, `hook.py` —
    GitHub client, distribution, persistence, sandboxing, init scaffolding, hook shim.
  - `reporters/` — `html.py`, `json_reporter.py`, `markdown.py`, `sarif.py`, `synthesis_html.py`.
  - `web/` — FastAPI dashboard: `app.py`, `central.py`, `auth.py`, `static/`.
  - `core/derive/`, `core/detection/`, `fleet/`, `workshop/` — present as package dirs; contained
    only `__pycache__` at read time (no committed `.py` sources observed).
- `guidelines/` — shipped YAML rule referential (e.g. `languages/` dimension, `categories.yml`).
- `scripts/` — `quality_gate.py` (regression gate).
- `tests/` — test suite (incl. `tests/e2e`, ignored by default pytest run).
- `legal/`, `docs/` — supporting docs. Root: `Dockerfile`, `action.yml` (GitHub Action),
  `.pre-commit-hooks.yaml`.

## Entrypoints

- **CLI** (`guideline_checker.cli:main`) subcommands: `check`, `init`, `synthesize` (multi-repo
  rolled-up report), `web`, `central`, `push`, `fix`.
- **Pre-commit hook** — declared in `.pre-commit-hooks.yaml` (`hook.py` shim).
- **GitHub Action** — `action.yml`.
- **Web dashboard** — FastAPI app under `guideline_checker/web/` (served via `web` subcommand /
  `web-local` / `web-up`).

## Data & external dependencies

- **Rule sources (inputs):** instruction files in the scanned repo
  (`.github/instructions/*.instructions.md`, `.github/copilot-instructions.md`,
  `CLAUDE.md` / `.claude/CLAUDE.md`, `AGENTS.md` / `.claude/agents/*.md`) and the structured
  `guidelines/<dimension>/*.yml` referential.
- **Outputs:** HTML / JSON / Markdown / SARIF 2.1.0 reports; baseline JSON files.
- **External services:** GitHub (via `gh_client.py`, for `push`/Action use). Web dashboard auth
  supports API key, local username/password, LDAP (`ldap3`), and OIDC/JWT (`PyJWT`) — configured
  through env vars (`AUTH_ENABLED`, `AUTH_MODE`, `API_KEY`, `LDAP_URL`, `OIDC_*`, `SCAN_ROOT`,
  `CENTRAL_STORE`); see `.env.example`. No hardcoded secrets — values come from the environment.

## Build & test (real commands)

From the `Makefile`:

```bash
make install        # install package deps
make install-dev    # package + dev deps
make lint           # ruff linting
make format-check   # ruff format check (no changes)
make typecheck      # mypy
make test           # pytest
make test-cov       # pytest with coverage
make e2e            # Playwright E2E (starts its own server)
make ci             # lint + format-check + typecheck + docker-test (full local gate)
```

Containerised targets: `make docker-build`, `docker-up`, `docker-down`, `docker-test`,
`docker-lint`, `docker-audit` (dependency vulnerability audit). Web dashboard:
`make web-local` (native, port 8080) / `make web-up` (containerised, port 8080).
Compose (`docker-compose.yml`) defines `frontend`, `lint`, and `test` services.
Quality gate: `make quality-gate-baseline` / `make quality-gate-verify`.
Changelog: `make changelog` (git-cliff).
