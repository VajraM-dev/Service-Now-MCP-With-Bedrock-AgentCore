FROM ghcr.io/astral-sh/uv:python3.11-bookworm-slim
WORKDIR /app
COPY pyproject.toml uv.lock ./
RUN uv sync --frozen --no-dev --no-cache
COPY server.py ./
EXPOSE 8000
CMD ["uv", "run", "--no-dev", "server.py"]
