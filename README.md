# ServiceNow Incident MCP

FastMCP server exposing 6 ServiceNow incident tools over streamable HTTP at `/mcp`.

The caller's bearer token is forwarded straight to ServiceNow — no credentials are stored
server-side, and every call runs under the ACLs of whoever the token belongs to.

| Tool | Purpose |
|---|---|
| `list_incidents` | search with a ServiceNow encoded query |
| `get_incident` | fetch by `INC…` number or sys_id, with the journal thread |
| `create_incident` | new incident |
| `update_incident` | patch arbitrary fields |
| `add_comment` | append a work note or customer comment |
| `resolve_incident` | state=6 + close_code + close_notes in one write |

## Run it

```bash
uv sync
uv run --env-file .env server.py          # http://localhost:8000/mcp
```

Or in a container:

```bash
docker build -t servicenow-mcp .
docker run -p 8000:8000 -e SERVICENOW_INSTANCE_URL=https://dev12345.service-now.com servicenow-mcp
```

### Deploy to Azure Functions

```bash
export AZURE_RESOURCE_GROUP=<an existing resource group>
SERVICENOW_INSTANCE_URL=https://dev12345.service-now.com ./deploy-azure.sh
./teardown-azure.sh --dry-run   # preview
./teardown-azure.sh             # remove everything it made
```

Flex Consumption, remote build, no Docker — `function_app.py` hands `server.py`'s ASGI app to the
Functions host, same `/mcp` transport. Written to be safe in a group that already holds someone
else's live resources: it creates three tagged resources, both scripts refuse to touch anything they
did not tag, and there is no `az group delete` in the teardown. `docs/azure-functions.md` covers the
packaging, the auth posture, the three traps, and why lifespan and buffered SSE bodies are the two
things that could have broken.

### Connect it to Azure AI Foundry

Foundry's MCP tool dialog has an **OAuth Identity Passthrough** mode that matches this server
exactly: point Auth URL at `<instance>/oauth_auth.do` and Token/Refresh URL at
`<instance>/oauth_token.do`, give it the `mcp-client` credentials, and Foundry runs the same browser
consent flow `login.py` does, then sends the user's ServiceNow token on every call.
`docs/azure-foundry.md` has the full field mapping — and the redirect URL you have to add to the
ServiceNow OAuth record first.

Call it with `Authorization: Bearer <servicenow-oauth-token>`:

```bash
eval "$(uv run --env-file .env login.py)"   # browser login, returns a token
SERVICENOW_TOKEN=$SERVICENOW_TOKEN uv run test_client.py
```

`.env` needs `SERVICENOW_INSTANCE_URL`, plus `SN_CLIENT_ID` / `SN_CLIENT_SECRET` for `login.py`.
The server itself only reads `SERVICENOW_INSTANCE_URL`.

## Test

```bash
uv run test_server.py                        # offline: token extraction, path-traversal rejection
uv run --group azure test_function_app.py    # offline: MCP through the Azure ASGI shim
```

## Docs

```bash
uv run --group docs mkdocs serve -a 127.0.0.1:8001
```

Covers the passthrough pattern, ServiceNow setup and its traps, the tool reference, troubleshooting,
design decisions, and a build log.

## Branches

- `master` — a plain HTTP MCP server, no cloud coupling
- `azure-functions` — this: Azure Functions on Flex Consumption, tag-guarded deploy and teardown
  inside a shared resource group
- `lambda-web-adapter` — AWS Lambda behind the Lambda Web Adapter, with a public function URL and
  one-command teardown
- `bedrock-agentcore` — a working deployment to AWS Bedrock AgentCore Runtime, with IAM SigV4
  inbound auth and one-command teardown
- `jwt-inbound-auth` — an experiment in using the ServiceNow token as the AgentCore inbound JWT.
  It does not work, and the branch records why
