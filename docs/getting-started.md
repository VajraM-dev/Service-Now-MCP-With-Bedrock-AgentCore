# Getting started

From a clean checkout to a running server, a minted token, and a green self-check.

## Prerequisites

| Requirement | Why |
| --- | --- |
| Python 3.11+ | `requires-python = ">=3.11"`; the deployed runtime is `PYTHON_3_11` |
| [uv](https://docs.astral.sh/uv/) | the only packaging tool used here — `uv sync`, `uv run`, `uv export` |
| AWS CLI, configured credentials | only for [deployment](deployment.md) and teardown, not for local runs |
| A ServiceNow instance with an OAuth app | see [ServiceNow setup](servicenow-setup.md) |

A Personal Developer Instance is enough. You do **not** need Docker, ECR, or an ARM64 builder.

## Repo layout

| File | Purpose |
| --- | --- |
| `server.py` | the entire MCP server — six tools, token passthrough, `mcp.run(...)` entrypoint |
| `login.py` | browser `authorization_code` login; prints `export SERVICENOW_TOKEN=…` |
| `get_token.sh` | password-grant fallback for minting a token; often blocked by MFA |
| `deploy.sh` | configure + deploy to AgentCore Runtime as `direct_code_deploy` |
| `teardown.sh` | `agentcore destroy` plus the CloudWatch log groups destroy leaves behind |
| `test_client.py` | end-to-end smoke test against localhost or a deployed runtime |
| `test_server.py` | offline self-check — token precedence, SigV4 guard, path-traversal rejection |
| `pyproject.toml` | two runtime deps (`fastmcp`, `httpx`); the SigV4 client lives in the `dev` group |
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
    `server.py` reads `os.environ` and nothing else — no `python-dotenv`, no file discovery. In
    production AgentCore injects `SERVICENOW_INSTANCE_URL` as a real environment variable
    (`agentcore deploy --env`), so a dotenv loader would be dead weight in the container and a
    second, divergent config path to reason about. `uv run --env-file` does the same job locally,
    outside the process.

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
MCP_URL=http://localhost:8000/mcp uv run test_client.py
```

`test_client.py` reads `SERVICENOW_TOKEN` from the environment — step 4 exported it. With `MCP_URL`
set it uses a plain streamable-HTTP transport and sends `Authorization: Bearer $SERVICENOW_TOKEN`;
without it, it signs SigV4 against a deployed runtime instead. It lists the tools, then calls
`list_incidents` with `limit=3` and pretty-prints the result.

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

## Offline self-check

```bash
uv run test_server.py
```

No network, no ServiceNow instance, no credentials — it stubs `get_http_headers` and `_call`, and
prints `ok`. It covers the three things in `server.py` that are easy to break silently:

| Check | What it pins down |
| --- | --- |
| Token extraction precedence | `X-Amzn-…-Custom-ServiceNow-Token` wins over `Authorization`; the `Bearer ` scheme is stripped case-insensitively; a missing token raises rather than calling ServiceNow anonymously |
| SigV4 guard | an `AWS4-HMAC-SHA256` value in `Authorization` is never mistaken for a ServiceNow token — on a deployed runtime that header always holds the AWS signature |
| Path-traversal rejection | `_sys_id` accepts only `INC\d+` or a 32-char hex sys_id; `../sys_user` and friends are refused *before* any lookup, because that value lands in a URL path |

Run it after touching `_token` or `_sys_id`.

## Docs

```bash
uv run --group docs mkdocs serve
```

Serves the site at `http://127.0.0.1:8000` — stop the MCP server first, or pass `-a 127.0.0.1:8001`.
Requires a `docs` dependency group in `pyproject.toml` carrying `mkdocs-material`. It never reaches
the deployed bundle: `uv export` emits only the default groups, and `--no-dev` drops `dev` on top of
that.

## Next

- [Authentication](authentication.md) — why the token travels on a custom header once deployed
- [Deployment](deployment.md) — AgentCore Runtime, the zip shim, teardown
- [Tool reference](tools.md) — parameters and response shapes
