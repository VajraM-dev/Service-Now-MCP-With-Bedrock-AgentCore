# Building an MCP server with downstream auth

How to build an MCP server that calls a downstream API **as the end user** — forwarding the caller's
own credential instead of holding one of its own — and how to deploy it to AWS Bedrock AgentCore
Runtime.

ServiceNow is the worked example throughout. The pattern is the point.

!!! warning "You are reading the `bedrock-agentcore` branch"
    This version deploys to AWS Bedrock AgentCore Runtime behind IAM SigV4. It is verified end to
    end, but SigV4 requires callers to **sign every request**, which Claude Code, MCP Inspector,
    Azure AI Foundry, and the OpenAI Agents SDK cannot do — each would need a signing proxy.

    **The `master` branch is the simpler answer:** the same six tools over plain HTTP with
    `Authorization: Bearer <token>`, no cloud coupling, two runtime dependencies, and a Dockerfile.
    Every MCP client can talk to it, and the auth layer is six lines.

    Stay here for the managed-runtime deployment, or to see what happens when an inbound auth layer
    claims the `Authorization` header and the downstream credential has to move elsewhere. That
    collision — and the failed attempt to collapse both credentials into one — is what pushed the
    project back to plain HTTP.

## The problem this solves

An MCP server that talks to a real system has to answer one question before anything else: *whose
permissions apply?*

The easy answer is a stored service account. It is also usually the wrong one. Every caller then acts
with the service account's rights, the downstream audit trail attributes every change to a single
identity, and the MCP server becomes a confused deputy — happy to do anything the service account
can do, for anyone who can reach it.

The alternative is **credential passthrough**: the caller supplies their own token on each request,
the server forwards it verbatim, and the downstream system's existing authorization does the rest.

That is what this server does. It stores nothing, caches nothing, refreshes nothing, and holds no
credentials in the container. Roughly 140 lines.

## The two layers people conflate

| Layer | Mechanism here | Answers |
|---|---|---|
| **Inbound** | AWS IAM SigV4 | *May you call this MCP server at all?* |
| **Downstream** | Forwarded user token | *What may you do once you are in?* |

Different systems, different failure modes, debugged separately. Conflating them is the most common
source of confusion in this design.

## The trap worth knowing before you start

Both layers want the `Authorization` header.

Inbound auth takes it — SigV4 puts a signature there, a JWT authorizer puts a bearer token there.
So on a deployed server, the downstream credential usually **cannot** travel in `Authorization`,
even though that is the obvious place for it and the place it works fine locally.

Here the downstream token rides `X-Amzn-Bedrock-AgentCore-Runtime-Custom-ServiceNow-Token`,
explicitly allowlisted at deploy time. The server checks that header first, falls back to
`Authorization` for local development, and refuses any value starting with `AWS4-` so an inbound
signature is never mistaken for a downstream credential.

Get the precedence backwards and every deployed call fails. That very bug was caught in review here,
before deployment — see the [build log](build-log.md).

Full treatment: [Downstream credential passthrough](downstream-auth.md).

## Architecture

```
MCP client                AgentCore Runtime              Downstream API
    │                            │                            │
    │  SigV4-signed POST /mcp    │                            │
    │  X-Amzn-…-ServiceNow-      │                            │
    │    Token: <user token>     │                            │
    ├───────────────────────────>│                            │
    │                            │  forwarded verbatim        │
    │                            ├───────────────────────────>│
    │                            │  Authorization: Bearer …   │
    │                            │<───────────────────────────┤
    │<───────────────────────────┤                            │
```

## Stack

- **FastMCP 3.4.7** — streamable HTTP at `/mcp`, `stateless_http=True`
- **httpx** — the only other runtime dependency
- **uv** — packaging; `uv export --no-dev` builds the deployment bundle
- **Bedrock AgentCore Runtime** — `direct_code_deploy`: no Docker, no ECR, no ARM64 cross-build
- **bedrock-agentcore-starter-toolkit** — `agentcore configure` / `deploy` / `destroy`

## Where to start

**Building your own:**

- [Downstream credential passthrough](downstream-auth.md) — the pattern, generalized
- [Building an MCP server for AgentCore](building.md) — the runtime contract, tool design, validation
- [Deployment](deployment.md) — deploy and tear down, with every flag explained

**Running this one:**

- [Getting started](getting-started.md) — install, run locally, self-check
- [ServiceNow setup](servicenow-setup.md) — OAuth application, roles, scope restriction
- [Tool reference](tools.md) — the six incident tools

**Understanding it:**

- [Troubleshooting](troubleshooting.md) — every failure hit during this build, with the fix
- [Decisions](decisions.md) — why it is shaped this way, and what was rejected
- [Build log](build-log.md) — what broke, in order, and what generalizes
