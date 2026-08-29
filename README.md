# ServiceNow Incident MCP — Bedrock AgentCore deployment

> **You are on the `bedrock-agentcore` branch.** This version deploys to AWS Bedrock AgentCore
> Runtime with IAM SigV4 inbound auth. It works and is verified end to end, but SigV4 means
> **callers must sign every request** — which Claude Code, MCP Inspector, Azure AI Foundry, and the
> OpenAI Agents SDK cannot do.
>
> **If you just want an MCP server, use `master` instead.** It is the same six tools over plain
> HTTP with `Authorization: Bearer <token>`, no cloud coupling, two dependencies, and a Dockerfile.
> Every MCP client can talk to it.
>
> Stay here if you specifically want the managed-runtime deployment, or want to see how an inbound
> auth layer that claims the `Authorization` header changes the design.

FastMCP server exposing 6 ServiceNow incident tools over streamable HTTP at `/mcp`.
The caller's bearer token is forwarded straight to ServiceNow — no credentials are stored server-side.

Full documentation: `uv run --group docs mkdocs serve` — setup, tool reference, deployment,
troubleshooting, design decisions, and a build log of everything that broke along the way.

| Tool | Purpose |
|---|---|
| `list_incidents` | search with a ServiceNow encoded query |
| `get_incident` | fetch by `INC…` number or sys_id, with the journal thread |
| `create_incident` | new incident |
| `update_incident` | patch arbitrary fields |
| `add_comment` | append a work note or customer comment |
| `resolve_incident` | state=6 + close_code + close_notes in one write |

## ServiceNow setup

In the instance UI: **Application Registry** → New → *Create an OAuth API endpoint for external
clients*. Name it `mcp-client`, save, then copy the Client ID and Secret. Confirm the API user holds
the `snc_platform_rest_api_access` role, or every Table API call returns 403 regardless of admin.

`.env` (gitignored):

```
SERVICENOW_INSTANCE_URL=https://dev12345.service-now.com
SN_CLIENT_ID=...        # only used by get_token.sh, never by the server
SN_CLIENT_SECRET=...
```

## Auth model

The server does no OAuth. It reads the caller's token off each request header and forwards it
verbatim to ServiceNow — nothing is cached, stored, or refreshed, and the container holds no
credentials. Every call runs under the ACLs of whoever the token belongs to, and token lifetime is
the caller's problem. `get_token.sh` is a local convenience for producing a token to test with;
it is not part of the server.

## Run locally

```bash
uv sync
uv run --env-file .env server.py
```

Call it with `Authorization: Bearer <servicenow-oauth-token>`. Tokens last 30 minutes:

```bash
eval "$(uv run --env-file .env login.py)"   # browser login + consent, returns a token
MCP_URL=http://localhost:8000/mcp uv run test_client.py
```

`login.py` is the authorization_code flow — it opens the instance login page, you authenticate and
consent there, and only the code comes back here to be exchanged. Requires
`Redirect URL = http://localhost:8765/callback` on the `mcp-client` record.

`get_token.sh` is the password-grant fallback (`SN_USERNAME`/`SN_PASSWORD` from `.env`, or prompted).
Useful for scripting, but ServiceNow restricts that grant on newer releases.

## Deploy to Bedrock AgentCore

```bash
uv tool install bedrock-agentcore-starter-toolkit
SERVICENOW_INSTANCE_URL=https://dev12345.service-now.com ./deploy.sh
```

Deploys as `direct_code_deploy` (no Docker, no ECR, no ARM64 build) with `--protocol MCP`.
Inbound auth is IAM SigV4, so callers sign requests with AWS credentials.

**On a deployed runtime the `Authorization` header carries the SigV4 signature**, so the ServiceNow
token travels in `X-Amzn-Bedrock-AgentCore-Runtime-Custom-ServiceNow-Token` — AgentCore only forwards
custom headers under that prefix, and only when allowlisted at configure time. The server accepts
either that header or a plain `Authorization: Bearer` for local runs.

```bash
export AGENT_RUNTIME_ARN=<arn printed by deploy.sh>
SERVICENOW_TOKEN=... uv run test_client.py
```

## Tear down

```bash
./teardown.sh --dry-run   # preview
./teardown.sh             # delete everything
```

`agentcore destroy` removes the runtime and endpoint, the IAM execution role, the CodeBuild project,
and the uploaded code artifacts in S3. It does not touch CloudWatch log groups, so the script deletes
those itself.

It deletes the execution role unless another agent in the same local `.bedrock_agentcore.yaml`
references it — a role shared with an agent configured elsewhere would go with it. Only relevant if
you point `--execution-role` at a pre-existing role.

## Notes

- `AGENT_NAME` (default `servicenow_incidents`) and `AWS_REGION` (default `us-east-1`) override the defaults in both scripts. AgentCore names allow letters, digits, and underscores only.
- `priority` is derived by ServiceNow from `impact` + `urgency`; set those, never `priority`.
- `close_code` values differ per instance. List them with
  `GET /api/now/table/sys_choice?sysparm_query=name=incident^element=close_code`.
