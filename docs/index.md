# Building an MCP server with downstream auth

An MCP server that calls a downstream API **as the end user** — forwarding the caller's own bearer
token instead of holding a credential of its own.

ServiceNow is the worked example. The pattern is the point.

## The problem this solves

An MCP server that talks to a real system has to answer one question before anything else: *whose
permissions apply?*

The easy answer is a stored service account. It is also usually the wrong one. Every caller then
acts with the service account's rights, the downstream audit trail attributes every change to a
single identity, and the MCP server becomes a confused deputy — happy to do anything the service
account can do, for anyone who can reach it.

The alternative is **credential passthrough**: the caller supplies their own token on each request,
the server forwards it verbatim, and the downstream system's existing authorization does the rest.

## The whole design

```python
def _token() -> str:
    raw = get_http_headers(include={"authorization"}).get("authorization", "")
    token = raw[7:] if raw.lower().startswith("bearer ") else raw
    if not token:
        raise ValueError("Missing token. Send Authorization: Bearer <servicenow-oauth-token>.")
    return token
```

That is the entire auth layer. Nothing is stored, cached, refreshed, or minted. The container holds
no credentials. Every call runs under the ACLs of whoever the token belongs to, and token lifetime
is the caller's problem — which is exactly where it belongs.

```
MCP client                    this server                    ServiceNow
    │                              │                              │
    │  POST /mcp                   │                              │
    │  Authorization: Bearer <t>   │                              │
    ├─────────────────────────────>│                              │
    │                              │  forwarded verbatim          │
    │                              ├─────────────────────────────>│
    │                              │  Authorization: Bearer <t>   │
    │                              │<─────────────────────────────┤
    │<─────────────────────────────┤                              │
```

## Tools

| Tool | Purpose |
|---|---|
| `list_incidents` | search with a ServiceNow encoded query |
| `get_incident` | fetch by `INC…` number or sys_id, with the journal thread |
| `create_incident` | new incident |
| `update_incident` | patch arbitrary fields |
| `add_comment` | append a work note or customer-visible comment |
| `resolve_incident` | state, close code, and notes in one write |

Full parameter and response detail in the [Tool reference](tools.md).

## Stack

- **FastMCP** — streamable HTTP at `/mcp`, `stateless_http=True`
- **httpx** — the only other runtime dependency
- **uv** — packaging
- **Dockerfile** — runs anywhere that runs a container

Two runtime dependencies. The server is a single file, roughly 130 lines.

!!! note "No inbound auth of its own"
    The server is deliberately unauthenticated at the MCP layer — an invalid token simply fails at
    ServiceNow. That is fine on a private network or behind a gateway, but a publicly exposed
    instance is an open proxy and a DoS surface. See [Authentication](authentication.md).

## A note on deployment

This is an ordinary HTTP service. Run the container anywhere that terminates TLS and routes `/mcp`.

Two git branches hold fully working deployments: `lambda-web-adapter` puts it on AWS Lambda behind
the Lambda Web Adapter with a public function URL, and `bedrock-agentcore` deploys to AWS Bedrock
AgentCore Runtime, including IAM SigV4 inbound auth and one-command teardown. The latter is a worked
example of a managed-runtime deployment — and of what happens when an inbound auth layer claims the
`Authorization` header and the downstream token has to move elsewhere. That complexity is the reason
it lives on a branch rather than here.

## Where to go next

**Building your own:**

- [Downstream credential passthrough](downstream-auth.md) — the pattern, generalized
- [Building an MCP server](building.md) — serving over HTTP, tool design, validation

**Running this one:**

- [Getting started](getting-started.md) — install, run locally, self-check
- [ServiceNow setup](servicenow-setup.md) — OAuth application, roles, scope restriction
- [Tool reference](tools.md) — the six incident tools
- [Authentication](authentication.md) — the token model and how to get one

**Understanding it:**

- [Troubleshooting](troubleshooting.md) — every failure hit during this build, with the fix
- [Decisions](decisions.md) — why it is shaped this way, and what was rejected
- [Build log](build-log.md) — what broke, in order, and what generalizes
