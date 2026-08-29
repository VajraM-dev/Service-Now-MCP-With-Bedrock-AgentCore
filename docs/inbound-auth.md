# Choosing inbound auth

Inbound auth answers *may you call this MCP server at all?* — a separate question from what the
forwarded downstream credential answers. See [Downstream credential passthrough](downstream-auth.md)
for the other layer.

AgentCore offers two options, and the choice is made at deploy time.

!!! important "One at a time — but versions are the escape hatch"
    A given runtime version is **either** SigV4 **or** JWT, never both simultaneously. But AWS
    documents that you can *"create different versions of your AgentCore Runtime and configure them
    for different inbound authorization types"* — so one runtime can serve AWS-native callers over
    SigV4 and external clients over JWT, on separate versions. That is often the cleanest answer to
    a mixed audience.

## What SigV4 actually is

**AWS Signature Version 4** is the request-signing scheme behind every AWS API call. It is not a
token you paste into a header.

You hold an access key ID and a secret key. **The secret never goes over the wire.** For each
request the client:

1. Builds a canonical string from the request — HTTP method, path, sorted query parameters,
   selected headers, a SHA-256 hash of the body, and a timestamp.
2. Derives a signing key by chained HMAC: `secret → date → region → service → "aws4_request"`.
3. HMACs the canonical string with that derived key.
4. Sends the result in the `Authorization` header:

```
Authorization: AWS4-HMAC-SHA256 Credential=AKIA…/20260829/us-east-1/bedrock-agentcore/aws4_request,
               SignedHeaders=content-type;host;x-amz-date;x-amzn-…-servicenow-token,
               Signature=deadbeef…
```

The server recomputes the same value and compares. That `AWS4-` prefix is exactly what `server.py`
checks for and rejects, so an inbound signature is never mistaken for a downstream credential.

Note `SignedHeaders` in that example: the custom passthrough header is **covered by the signature**.
Anything that rewrites headers in transit breaks it.

## Why it is not just a bearer token

| | Bearer token | SigV4 |
|---|---|---|
| Secret transmitted | Every request | Never |
| A stolen credential lets an attacker… | do anything until expiry | replay only that one request, within ~5 minutes |
| Bound to request content | No | Yes — change a byte and the signature breaks |
| Needs an identity provider | Yes | No, uses IAM |
| Any HTTP client can send it | Yes | **No — requires signing code** |

That last row drives every practical decision below.

## When SigV4 is right

- The caller is an AWS principal — a Lambda, an ECS task, an EC2 instance, a developer with a
  profile. Roles and temporary credentials work automatically.
- You do not want to run an identity provider.
- Authorization is naturally expressed as an IAM policy on
  `bedrock-agentcore:InvokeAgentRuntime`.
- The client is Python or another language with a real AWS SDK available in the request path.

This is why it was chosen here: zero additional infrastructure, and the calling identity is already
managed.

## When SigV4 is wrong

**1. The caller is not an AWS principal.** Azure AI Foundry, a partner system, a SaaS integration, a
browser. Issuing AWS credentials to an external party to solve an auth problem is worse than the
problem.

**2. The client cannot sign.** The most common blocker in practice. Signing happens inside the HTTP
layer, per request, over the actual bytes — you cannot paste a signature into a config file.

| Client | Can SigV4-sign? |
|---|---|
| Python with `mcp-proxy-for-aws` / boto3 | Yes |
| Strands Agents (AWS) | Yes |
| LangChain via `auth=SigV4HTTPXAuth(...)` | Yes |
| Claude Desktop / Claude Code | No — needs a local proxy |
| MCP Inspector | No |
| Azure AI Foundry | No |
| OpenAI Agents SDK remote MCP tool | No |

**3. You need per-end-user identity.** IAM tells the server which *AWS principal* called, not which
of *your users*. If authorization varies per human, IAM is the wrong axis — you would be encoding
user identity in a header anyway, defeating the point.

**4. Anything rewrites headers in transit.** A proxy, CDN, or gateway that touches a signed header
invalidates the signature.

**5. It occupies `Authorization`.** Which is why the downstream token needs its own header here.

## The alternative: a JWT authorizer

`customJWTAuthorizer` with a `discoveryUrl` and allowed client IDs, backed by Cognito, Entra ID,
Auth0, or Okta. Callers send a plain `Authorization: Bearer <jwt>` — something any HTTP client can
do — and the token carries your users' identity and claims.

```python
authorizerConfiguration={
    "customJWTAuthorizer": {
        "discoveryUrl": "https://…/.well-known/openid-configuration",
        "allowedClients": ["<client-id>"],
    }
}
```

**Cost:** you must run or integrate an identity provider, and token issuance and refresh become your
problem.

**What it does not solve.** With a JWT authorizer, `Authorization` carries the JWT — so the
downstream credential *still* needs its own header. The custom-header pattern is not a SigV4
artifact; it is inherent to having two auth layers. What changes is that AgentCore will now permit
`Authorization` in the header allowlist, which SigV4 runtimes cannot — verbatim from the docs:
*"The `Authorization` header requires the agent runtime to be configured with a
`customJWTAuthorizer` for OAuth-based inbound access."*

But two static headers is a trivial ask — every MCP client can send them. **The difficulty was never
the header count, it was the signing requirement.** That is what a JWT authorizer removes.

## What may be allowlisted

`requestHeaderAllowlist` accepts any HTTP header not on AgentCore's restricted list. Limits: **20
headers per runtime, 4KB per value**, names case-insensitive, no duplicates.

| Pattern | Allowed? |
|---|---|
| `x-amz-*` | Never — reserved for SigV4 |
| `x-amzn-*` | Banned, **except** the `X-Amzn-Bedrock-AgentCore-Runtime-Custom-` prefix |
| `Authorization` | Only with a `customJWTAuthorizer` |
| `Content-Type`, `Accept*`, `Host`, `Cookie`, `X-Forwarded-*`, CORS headers | Restricted, never forwarded |
| Anything else (`X-Api-Key`, `X-ServiceNow-Token`) | Allowed on current releases |

!!! note "Why this project uses the long prefixed name"
    A plain `X-ServiceNow-Token` works on current releases. The `X-Amzn-Bedrock-AgentCore-Runtime-Custom-`
    prefix is retained for backward compatibility, and the installed toolkit's own help text still
    describes the older, narrower rule. The prefixed form is valid under both, at no cost — so it is
    the safe choice, not the only working one.

## Decision table

| Situation | Choose |
|---|---|
| Callers are AWS workloads or developers | **SigV4** |
| Callers are your own users, via your own app | **SigV4** (the app signs) |
| Callers are Azure Foundry, a SaaS, or a partner | **JWT** |
| Client is Claude Desktop, Inspector, or similar | **JWT**, or a local signing proxy |
| Per-user identity must reach the server | **JWT** |
| You already run Cognito / Entra / Auth0 | **JWT** — most of the cost is paid |
| You want zero extra infrastructure | **SigV4** |

## The escape hatch: a signing proxy

You can keep SigV4 on the runtime and put something in front that accepts what the client *can*
send and re-signs outbound. `mcp-proxy-for-aws` does this as a **stdio** bridge, which suits desktop
MCP clients:

```bash
uvx mcp-proxy-for-aws@1.6.4 <agentcore-url> --service bedrock-agentcore --region us-east-1
```

!!! warning "The proxy cannot carry the downstream token"
    Its `--metadata` flag injects into the JSON-RPC `_meta` field, **not** HTTP headers. There is no
    flag to add a custom HTTP header, so this passthrough design's ServiceNow token cannot travel
    through the stdio proxy. For remote HTTP clients you would need your own proxy — API Gateway,
    Lambda, or a small container — which is real infrastructure with real latency.

For anything that cannot sign and needs the passthrough header, a JWT authorizer is usually the
cheaper answer.
