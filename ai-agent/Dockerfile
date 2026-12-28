# syntax=docker/dockerfile:1.7
FROM ghcr.io/astral-sh/uv:latest AS uv
FROM python:3.12-slim

# Debian security fixes newer than the base image.
RUN apt-get update && apt-get upgrade -y && rm -rf /var/lib/apt/lists/*

COPY --from=uv /uv /uvx /bin/

WORKDIR /app
ENV PATH="/app/.venv/bin:$PATH"

COPY pyproject.toml uv.lock ./
RUN uv sync --frozen --no-dev

COPY agent_api.py agent_runtime.py assurance.py config.py errors.py identity.py logging_utils.py mcp_client.py models.py scoped_tool.py security.py ./

USER 10001

EXPOSE 8000

CMD ["uvicorn", "agent_api:app", "--host", "0.0.0.0", "--port", "8000"]
