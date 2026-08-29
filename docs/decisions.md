# Decisions

Why the design is shaped this way, including the options that were rejected.

## Credential passthrough rather than stored credentials

**Decision.** The server holds no ServiceNow credentials. It reads the caller's token off the
request header and forwards it verbatim.

**Why.** A stored service account would make the server a confused deputy: every caller would act
with the service account's permissions, and the ServiceNow audit trail would attribute every change
to one identity. With passthrough, authorization is delegated entirely to ServiceNow's own ACLs, the
blast radius of a compromised runtime is zero stored secrets, and incident activity is attributed to
the real user.

**Cost.** Token lifetime becomes the caller's problem — 30 minutes on this instance, with no refresh
handling in the server. That is the correct place for it to live.

## No inbound auth in the server itself

**Decision.** The MCP layer is unauthenticated. The bearer token is a *downstream* credential, not a
gate on this server.

**Why.** Adding an inbound layer means picking an identity system, and the right choice depends
entirely on where you run it — a private network needs nothing, a public endpoint wants a gateway,
a managed runtime brings its own. Baking one in would couple the server to a deployment shape.
An invalid token fails at ServiceNow regardless, so the server is never the thing protecting data.

**Cost, stated plainly.** A publicly exposed instance is an open proxy and a DoS surface. Requests
cannot reach data, but they can consume resources. Put a network boundary or a gateway in front.

**What this looked like when it wasn't true.** The `bedrock-agentcore` branch deploys behind IAM
SigV4, which claims the `Authorization` header — so the ServiceNow token has to move to a dedicated
header, and `_token()` must check that one *first*. An earlier revision checked `Authorization`
first and would have read the SigV4 signature as the ServiceNow token, failing every deployed call.
Caught in review. That is the general shape of the problem whenever an inbound layer exists, and the
reason it is worth keeping separate from the server's own logic.

## Deployments live on per-target branches

**Decision.** `master` stays a plain HTTP service with a `Dockerfile` and nothing cloud-specific.
Each working deployment gets its own branch: `bedrock-agentcore` for AWS Bedrock AgentCore Runtime,
`lambda-web-adapter` (this one) for AWS Lambda behind the Web Adapter.

**Why.** The AgentCore deployment was working and verified, but it dragged in SigV4 signing on every
client, a custom header name, a header allowlist, an ARN-encoded endpoint URL, and a toolkit whose
`direct_code_deploy` mode is gated behind a `zip` binary it never invokes. None of that is inherent
to the MCP server — all of it is inherent to that one runtime. Clients that cannot sign requests
(most of them) could not connect at all.

A plain HTTP server with a bearer token runs anywhere and every MCP client can talk to it. Each
deployment is preserved intact on its own branch for anyone who wants it — and the ones that are
worth having, like [AWS Lambda](lambda.md), add scripts beside `server.py` without touching it.

## The Lambda function URL is public

**Decision.** The deployed function URL is `AuthType: NONE`. Anyone can reach it.

**Why.** It is the same posture as running the plain HTTP server anywhere else, made explicit. The
server stores no credentials, so there is nothing on it to steal, and every request still has to
carry a live ServiceNow OAuth token — without one ServiceNow answers `401` and the caller gets
nothing.

**Considered and rejected: `AWS_IAM`.** SigV4 claims the `Authorization` header, which already
carries the caller's ServiceNow token. Adopting it means moving the token to a custom header and
editing `server.py` — the exact header collision the `bedrock-agentcore` branch ran into, and the
reason most MCP clients could not talk to that deployment at all.

**Cost, stated plainly.** The endpoint is reachable by anyone, and an unauthenticated request still
costs an invocation even though it can read nothing. The escape hatch is CloudFront with Origin
Access Control in front of an `AWS_IAM` function URL, which keeps the signing at the edge and away
from the MCP client. Details in [AWS Lambda](lambda.md#auth-posture).

## Strict validation on the incident identifier

**Decision.** `_sys_id()` accepts only `INC\d+` or 32 hex characters, and rejects everything else.

**Why.** The value lands in a URL path. Without validation, `update_incident("../sys_user/<sid>", …)`
PATCHes an arbitrary table — httpx normalizes the dot-segments — defeating the entire "six incident
tools" scoping. The host is pinned by `SERVICENOW_INSTANCE_URL` so there is no cross-host SSRF, but
table scoping is a real boundary, and the `incident` argument is LLM-supplied from text an attacker
may influence. ServiceNow ACLs are a weak backstop because integration tokens usually carry broad
table rights.

One regex closes the URL-path injection and the two encoded-query injections at once.

## One response shape across every tool

**Decision.** All five record-returning tools share `_OUT`: the same `sysparm_fields`,
`sysparm_display_value=true`, and `sysparm_exclude_reference_link=true`.

**Why.** The first live run exposed the problem: `create` returned `"state": "1"` and
`"priority": "5"` while `list` and `get` returned `"In Progress"` and `"5 - Planning"`. An agent
reading a value from one tool and writing it back through another would have silently corrupted it.
Uniformity here is worth more than per-tool tuning.

`add_comment` is the deliberate exception — it returns only `number` and `sys_updated_on`, because
nothing else about the record changed.

## `sysparm_input_display_value` removed

**Decision.** Inputs are raw values, not display labels.

**Why.** With that parameter set, ServiceNow interprets *inputs* as display labels — so a `caller_id`
given as a sys_id would not resolve, and `impact="1"` would be read as a label rather than a choice
value. It also disagreed with `resolve_incident`, which writes `state: "6"` without it. Two write
paths interpreting the same field differently is a bug waiting to happen.

**Cost.** Reference fields need sys_ids, which is less convenient for an LLM caller. A user-lookup
tool would fix that, and is out of scope for six incident tools.

## Two runtime dependencies, and no more

**Decision.** `fastmcp` and `httpx`. Everything else lives in a non-default dependency group.

**Why.** Dropping the AgentCore deployment also dropped `mcp-proxy-for-aws` and, with it, boto3 —
which existed solely to SigV4-sign requests from the test client. A server that speaks plain HTTP
and forwards a header needs no SDK. `docs` is a non-default group, so mkdocs never reaches the
image either.

## `--env-file` rather than dotenv in the server

**Decision.** The server reads plain environment variables; `.env` is loaded by `uv run --env-file`
locally and by `docker run -e` in a container.

**Why.** Every deployment target already has a way to set environment variables. Loading a dotenv
file inside the server would add a dependency and a code path that only ever runs on a developer
laptop.

## Browser authorization_code as the primary token flow

**Decision.** `login.py` implements authorization_code with a localhost callback. `get_token.sh`
(password grant) is kept as a scriptable fallback.

**Why.** It is what the user asked for and independently the correct flow: the browser handles MFA
and consent natively, no password reaches the machine running the tooling, and it sidesteps both
known causes of ROPC failure on a modern PDI. Stdlib only — `http.server`, `webbrowser`,
`urllib` — so it adds no dependency.

**Not MCP's own OAuth handshake.** FastMCP can advertise OAuth metadata and let the MCP client run
the browser flow itself, which is the most idiomatic answer and would remove `login.py` entirely.
It is the natural next step now that nothing competes for the `Authorization` header — it was
impossible under the previous SigV4 deployment. Left undone because ServiceNow publishes no OIDC
discovery document, which is the same gap that killed the single-token experiment in the
[build log](build-log.md).

## Errors surface the ServiceNow response body

**Decision.** `_call` raises `ServiceNow {status}: {body[:500]}`, and that reaches the MCP client.

**Considered and rejected: return only the status code.** The security review flagged that the body
reaches both the client and CloudWatch. But the caller *holds the token* — the body is their own
ACL-scoped error, containing nothing they could not fetch directly. Against that, the body is what
makes failures diagnosable: `Access to unscoped api is not allowed` and
`Data Policy Exception: … Resolution code` both named their own fix during this build.

The token itself cannot leak this way: it only ever travels in a request header, never in a URL or
query string, and Python's traceback formatter does not dump frame locals.
