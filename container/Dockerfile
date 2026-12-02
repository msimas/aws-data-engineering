# syntax=docker/dockerfile:1.7
# Lakehouse jobs image: `lakehouse ingest | load | dbt ...` (see src/lakehouse/cli.py).
# Built outside Terraform: ./build.sh <ecr-repo-url> [tag]. Terraform only references the tag.

ARG PYTHON_IMAGE=public.ecr.aws/docker/library/python:3.12-slim

# ---------------------------------------------------------------- build: resolve deps with uv
FROM ${PYTHON_IMAGE} AS build
COPY --from=ghcr.io/astral-sh/uv:0.10.2 /uv /bin/uv

ENV UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PYTHON_DOWNLOADS=never \
    UV_PROJECT_ENVIRONMENT=/app/.venv

WORKDIR /app

# Dependencies first (cached layer), from the lockfile only.
RUN --mount=type=cache,target=/root/.cache/uv \
    --mount=type=bind,source=uv.lock,target=uv.lock \
    --mount=type=bind,source=pyproject.toml,target=pyproject.toml \
    uv sync --locked --no-dev --no-install-project

# Then the project itself, installed non-editable so the runtime image needs no source tree.
COPY pyproject.toml uv.lock ./
COPY src ./src
RUN --mount=type=cache,target=/root/.cache/uv \
    uv sync --locked --no-dev --no-editable

# ---------------------------------------------------------------- runtime: no uv, no build cache
FROM ${PYTHON_IMAGE}

ENV PYTHONUNBUFFERED=1 \
    PATH=/app/.venv/bin:$PATH \
    DBT_PROJECT_DIR=/app/dbt \
    DBT_PROFILES_DIR=/app/dbt \
    DBT_SEND_ANONYMOUS_USAGE_STATS=false

RUN useradd --create-home --uid 1000 app
WORKDIR /app
COPY --from=build --chown=app:app /app/.venv /app/.venv
COPY --chown=app:app dbt /app/dbt
USER app

ENTRYPOINT ["lakehouse"]
CMD ["--help"]
