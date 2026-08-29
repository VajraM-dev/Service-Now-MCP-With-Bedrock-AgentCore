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

## IAM SigV4 for AgentCore inbound auth

**Decision.** No `authorizerConfiguration`; callers sign with AWS credentials.

**Rejected: JWT authorizer.** It requires standing up Cognito or another OIDC provider purely to gate
the endpoint, and a runtime is either SigV4 or JWT — never both. ServiceNow is not a usable issuer
for AgentCore's validator, so the JWT would have to come from a second identity system that exists
only to satisfy this check.

**Consequence.** SigV4 occupies the `Authorization` header, which forces the next decision.

## The ServiceNow token rides `X-Amzn-Bedrock-AgentCore-Runtime-Custom-ServiceNow-Token`

**Decision.** Deployed, the token travels in that header, allowlisted at `agentcore configure` time.

**Why not `Authorization`.** It is the SigV4 signature on a deployed runtime. AgentCore additionally
permits allowlisting `Authorization` *only* when a JWT authorizer is configured.

**Why not a plain custom name like `X-ServiceNow-Token`.** This was the original choice and it was
wrong. Research surfaced a 2026 release note allowing arbitrary custom headers, but the installed
toolkit's own help text still restricts the allowlist to `Authorization` or the
`X-Amzn-Bedrock-AgentCore-Runtime-Custom-*` prefix, and the toolkit does **no** client-side
validation — an invalid name passes straight through to `CreateAgentRuntime` and fails there. The
prefixed form is valid under both the old and new rules, at zero cost. When two sources disagree,
take the option that is correct under either.

**Precedence matters.** `_token()` checks the custom header *first*, then `Authorization`, and
rejects any value starting with `AWS4-`. An earlier version checked `Authorization` first, which
would have made every deployed call read the SigV4 signature as the ServiceNow token. Caught in
review, before deployment.

## `direct_code_deploy`, not a container

**Decision.** `--deployment-type direct_code_deploy`.

**Why.** The container path requires a `linux/arm64` cross-build (x86 images fail at runtime with
silent import errors), an ECR repository, a CodeBuild project, and a Docker daemon. This server has
two dependencies and no system-level requirements. CodeZip skips all of it, and teardown has fewer
resources to chase.

**Cost.** The `zip` precondition check, which is a toolkit bug rather than a real constraint. See
[Troubleshooting](troubleshooting.md).

## `bedrock-agentcore-starter-toolkit`, despite deprecation

**Decision.** Keep the Python toolkit rather than migrating to the npm `@aws/agentcore` CLI.

**Trade-off, stated plainly.** The new CLI is CFN-backed, so teardown is a single stack deletion and
strictly cleaner. But it requires npm and a `cdk bootstrap` of the account. The starter toolkit still
works, needs neither, and its gap — it does not delete CloudWatch log groups — is closed by six
lines in `teardown.sh`. For a single-agent project that is the better trade.

**Known sharp edge.** `agentcore destroy` deletes the IAM execution role unless another agent in the
same local `.bedrock_agentcore.yaml` references it. A role shared with an agent configured on another
machine would go with it. Only relevant if you pass `--execution-role` pointing at a pre-existing
role, which these scripts do not.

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

## Client-only dependencies excluded from the bundle

**Decision.** `mcp-proxy-for-aws` lives in the `dev` dependency group; `deploy.sh` runs
`uv export --no-dev`.

**Why.** It is needed only for SigV4 signing in `test_client.py`, and it pulls boto3. There is no
reason to ship boto3 into a runtime that never calls AWS APIs.

## `--env-file` rather than dotenv in the server

**Decision.** The server reads plain environment variables; `.env` is loaded by `uv run --env-file`
locally and by `--env` at deploy time.

**Why.** In production the configuration comes from AgentCore's environment. Loading a dotenv file
inside the server would add a dependency and a code path that only ever runs on a developer laptop.

## Browser authorization_code as the primary token flow

**Decision.** `login.py` implements authorization_code with a localhost callback. `get_token.sh`
(password grant) is kept as a scriptable fallback.

**Why.** It is what the user asked for and independently the correct flow: the browser handles MFA
and consent natively, no password reaches the machine running the tooling, and it sidesteps both
known causes of ROPC failure on a modern PDI. Stdlib only — `http.server`, `webbrowser`,
`urllib` — so it adds no dependency.

**Not MCP's own OAuth handshake.** FastMCP can advertise OAuth metadata and let the MCP client run
the flow, which would be the most idiomatic answer. It conflicts with SigV4 inbound auth on
AgentCore, so it is not available in this deployment shape.

## Errors surface the ServiceNow response body

**Decision.** `_call` raises `ServiceNow {status}: {body[:500]}`, and that reaches the MCP client.

**Considered and rejected: return only the status code.** The security review flagged that the body
reaches both the client and CloudWatch. But the caller *holds the token* — the body is their own
ACL-scoped error, containing nothing they could not fetch directly. Against that, the body is what
makes failures diagnosable: `Access to unscoped api is not allowed` and
`Data Policy Exception: … Resolution code` both named their own fix during this build.

The token itself cannot leak this way: it only ever travels in a request header, never in a URL or
query string, and Python's traceback formatter does not dump frame locals.
