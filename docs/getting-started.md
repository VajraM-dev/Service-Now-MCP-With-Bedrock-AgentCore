# Getting started

From a clean checkout to a running server, a minted token, and a green self-check.

## Prerequisites

| Requirement | Why |
| --- | --- |
| Python 3.11+ | `requires-python = ">=3.11"` |
| [uv](https://docs.astral.sh/uv/) | the only packaging tool used here — `uv sync`, `uv run` |
| A ServiceNow instance with an OAuth app | see [ServiceNow setup](servicenow-setup.md) |
| An AWS account and a configured `aws` CLI | **only for the Lambda deploy** — see [AWS Lambda](lambda.md) |

A Personal Developer Instance is enough. To *run* the server there is no cloud account, no CLI to
configure, and no build toolchain — it is a plain HTTP process, and Docker is optional. Deploying it
to Lambda is the exception: `deploy-lambda.sh` needs an AWS account, working `aws` credentials, and
`uv` to cross-install the Linux wheels.

## Repo layout

| File | Purpose |
| --- | --- |
| `server.py` | the entire MCP server — six tools, token passthrough, `mcp.run(...)` entrypoint |
| `login.py` | browser `authorization_code` login; prints `export SERVICENOW_TOKEN=…` |
| `get_token.sh` | password-grant fallback for minting a token; often blocked by MFA |
| `test_client.py` | end-to-end smoke test over streamable HTTP |
| `test_server.py` | offline self-check — token extraction, path-traversal rejection, instance-URL normalisation |
| `deploy-lambda.sh` | packages and deploys to AWS Lambda behind the Web Adapter; re-runnable |
| `teardown-lambda.sh` | removes every resource the deploy made; `--dry-run` previews |
| `lambda-run.sh` | the Lambda handler, shipped into the package as `run.sh` — not for running the server locally |
| `Dockerfile` | `uv`-based image; installs from the lockfile, runs `server.py` on port 8000 |
| `pyproject.toml` | two runtime deps (`fastmcp`, `httpx`); `mkdocs-material` in the `docs` group |
| `uv.lock` | the resolved dependency set — what `uv sync --frozen` and the Lambda package install from |
| `.gitattributes` | pins `*.sh` to LF; CRLF breaks `/bin/sh` in Git Bash and inside the Lambda package |
| `mkdocs.yml` | this site — Material theme, nav, admonition/superfences extensions |

## 1. Install

```bash
uv sync
```

## 2. Create `.env`

```bash
SERVICENOW_INSTANCE_URL=https://devXXXXXX.service-now.com
SN_CLIENT_ID=<client id>
SN_CLIENT_SECRET=<client secret>
```

`server.py` reads exactly one of these: `SERVICENOW_INSTANCE_URL`. The `SN_CLIENT_*` pair is used
only by `login.py` and `get_token.sh`. `.env` is gitignored.

## 3. Run locally

```bash
uv run --env-file .env server.py
```

Listens on `0.0.0.0:8000`, MCP at `/mcp`. Override the port with `PORT`.

!!! note "Why `--env-file` instead of loading dotenv in the server"
    `server.py` reads `os.environ` and nothing else — no `python-dotenv`, no file discovery. In a
    container the value arrives as a real environment variable (`docker run -e`), so a dotenv
    loader would be dead weight in the image and a second, divergent config path to reason about.
    `uv run --env-file` does the same job locally, outside the process.

## 4. Mint a token

```bash
eval "$(uv run --env-file .env login.py)"
```

Opens the instance login page, you authenticate and consent there, and the code is exchanged for a
token locally. Sets `SERVICENOW_TOKEN` in the current shell. Tokens last 30 minutes.

Full walkthrough, including the two failure modes that look like role problems but aren't, in
[ServiceNow setup](servicenow-setup.md).

## 5. Smoke test

```bash
SERVICENOW_TOKEN=... uv run test_client.py
```

Step 4 already exported `SERVICENOW_TOKEN`, so `uv run test_client.py` on its own is enough.
`MCP_URL` defaults to `http://localhost:8000/mcp` — set it only to point at a remote server. The
client opens a streamable-HTTP session sending `Authorization: Bearer $SERVICENOW_TOKEN`, lists the
tools, then calls `list_incidents` with `limit=3` and pretty-prints the result.

## Talking to it with curl

The server is stateless (`stateless_http=True`), so a `tools/call` needs no prior `initialize`
handshake and no session id:

```bash
curl -i -X POST http://localhost:8000/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -H "Authorization: Bearer $SERVICENOW_TOKEN" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call",
       "params":{"name":"list_incidents","arguments":{"limit":1}}}'
```

Both headers are mandatory. Omit `Accept: application/json, text/event-stream` and the request is
rejected before it reaches a tool.

!!! warning "The response is an SSE frame, not a JSON body"
    Even for a single one-shot call, the reply comes back as `text/event-stream`:

    ```
    HTTP/1.1 200 OK
    content-type: text/event-stream

    event: message
    data: {"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"[…]"}],"isError":false}}
    ```

    `jq` on that body returns nothing. Strip the `data: ` prefix first, or use an MCP client.
    Tool errors also arrive as `200 OK` with `"isError": true` — the HTTP status describes the
    transport, not the tool.

## Running in a container

```bash
docker build -t servicenow-mcp .
docker run -p 8000:8000 -e SERVICENOW_INSTANCE_URL=https://devXXXXXX.service-now.com servicenow-mcp
```

The image installs from `uv.lock` with `uv sync --frozen --no-dev`, copies `server.py`, and runs
`uv run --no-dev server.py`. Only `SERVICENOW_INSTANCE_URL` is needed — no ServiceNow credentials
go into the image or its environment, because the server has none. Everything above (curl,
`test_client.py`) works unchanged against `http://localhost:8000/mcp`.

## Offline self-check

```bash
uv run test_server.py
```

No network, no ServiceNow instance, no credentials — it stubs `get_http_headers` and `_call`, and
prints `ok`. It covers the things in `server.py` that are easy to break silently:

| Check | What it pins down |
| --- | --- |
| Token extraction | `_token()` reads `Authorization`; the `Bearer ` scheme is stripped case-insensitively; a bare token is taken as-is; a missing token raises rather than calling ServiceNow anonymously |
| Path-traversal rejection | `_sys_id` accepts only `INC\d+` or a 32-char hex sys_id; `../sys_user` and friends are refused *before* any lookup, because that value lands in a URL path |
| Instance URL normalisation | a trailing slash on `SERVICENOW_INSTANCE_URL` never produces a double-slashed Table API URL |

Run it after touching `_token` or `_sys_id`.

## Docs

```bash
uv run --group docs mkdocs serve -a 127.0.0.1:8001
```

Port 8001 because 8000 is the MCP server. Requires the `docs` dependency group in
`pyproject.toml`, which carries `mkdocs-material`; `--no-dev` in the Dockerfile keeps it out of the
image.

## Next

- [Authentication](authentication.md) — how the caller's token is forwarded, and what the server
  deliberately does not authenticate
- [Downstream credential passthrough](downstream-auth.md) — the general pattern
- [Tool reference](tools.md) — parameters and response shapes
