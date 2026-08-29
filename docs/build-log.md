# Build log

A chronological account of how this server was built, what broke, and what was verified. Kept
because the failures are more instructive than the finished code.

## 1. Research before code

Two parallel research passes ran before anything was written: one on the AgentCore Runtime MCP
contract and toolkit CLI, one on the ServiceNow Table API and FastMCP's header access.

Findings that changed the plan immediately:

- The starter toolkit is **deprecated** in favour of an npm CLI. Kept anyway — see
  [Decisions](decisions.md).
- **`direct_code_deploy` exists**, removing Docker, ECR, and the ARM64 cross-build from the plan.
- AgentCore's MCP contract is exact: `0.0.0.0:8000/mcp`, POST only, `stateless_http=True`.
- FastMCP's `get_http_headers()` **excludes `authorization` by default**; `include={"authorization"}`
  restores it. Easy to misread as a filter that would block other headers.

## 2. First implementation

`server.py`, six tools, roughly 140 lines. `pyproject.toml` with two runtime dependencies.

Verified before going further: `--protocol MCP` and `--deployment-type direct_code_deploy` both
exist on the installed CLI, and the toolkit performs no client-side validation of the header
allowlist — a fact that mattered later.

## 3. First bug, caught by a subagent

The agent writing `test_client.py` flagged that `_token()` checked `Authorization` before the custom
header. On a deployed runtime that header holds the SigV4 signature, which does not start with
`bearer `, so it would have been returned verbatim as the ServiceNow token and the custom header
would never have been reached. **Every deployed call would have failed.**

Fixed by reordering and adding an `AWS4-` guard. Found before deployment, by a reviewer that was not
the author.

## 4. Local smoke test

Server booted, all six tools registered, and — checked deliberately — a foreign `Host` header was
accepted, confirming FastMCP's host-origin protection would not reject AgentCore's fronting.

Verified the token actually reaches the outbound call by pointing at a fake instance and watching it
fail on DNS. A DNS error is proof the header propagated through FastMCP's worker thread.

## 5. Review passes

Two read-only reviewers ran in parallel: one for correctness and over-engineering, one for security.

**Security, HIGH.** `_sys_id()` returned any non-`INC` string verbatim into a URL path, and httpx
normalizes dot-segments — so `update_incident("../sys_user/<sid>", …)` would PATCH an arbitrary
table. Reproduced empirically by the reviewer. Fixed with strict `INC\d+` / 32-hex validation, which
also closed two encoded-query injections.

**Correctness, would-have-broken-deployment.** The allowlisted header name `X-ServiceNow-Token` is
not reliably accepted by `CreateAgentRuntime`. Switched to the
`X-Amzn-Bedrock-AgentCore-Runtime-Custom-*` prefix, valid under both old and new rules.

Also fixed: `get_incident` was returning the full ~130-field record twice over under
`display_value=all`; the journal query lacked an `element` filter and hard-failed on ACL denial;
`sysparm_input_display_value` contradicted the tool docstrings; `teardown.sh` aborted under
`pipefail` when there were no log groups; `PYTHONIOENCODING` was needed for the CLI's emoji output.

**Deleted rather than fixed:** a block in `teardown.sh` that tried to extract the S3 bucket name by
grepping `.bedrock_agentcore.yaml`. The regex matched the bare string `bedrock-agentcore` inside
every ARN, so `sort -u | head -1` always won with that — aiming `aws s3 rm` at a nonexistent bucket.
`agentcore destroy` already deletes those artifacts, later confirmed by dry-run.

## 6. ServiceNow OAuth

Three failures in sequence, each with a misleading error. Full detail in
[Troubleshooting](troubleshooting.md).

1. **Password grant returned `access_denied` / `server_error`.** Generic by design. Most likely MFA,
   which PDIs enforce and which ROPC cannot carry.
2. **Switched to the browser authorization_code flow** — `login.py`, stdlib only. This was also what
   the user wanted architecturally, not merely a workaround.
3. **Token minted, then 403 `Access to unscoped api is not allowed`.** The OAuth record's Scope
   Restriction was `Securely scoped`; the Table API is unscoped. Changed to `Broadly scoped` and
   re-minted, since scope is baked into the token.

## 7. End-to-end against the live instance

All six tools, real data:

| Tool | Result |
|---|---|
| `list_incidents` | live incidents returned; encoded queries work |
| `create_incident` | created INC0010001 |
| `add_comment` | work note and customer comment both landed |
| `update_incident` | `state → In Progress`, `urgency → 2 - Medium` |
| `get_incident` | full record plus journal, filtered to work_notes/comments |
| `resolve_incident` | `state → Resolved`, close code and notes set |

Failure paths confirmed too: invalid `close_code` rejected by data policy, path traversal blocked,
missing token blocked.

**What the live run exposed that review had not:** `create` and `update` returned raw codes (`"3"`,
`"6"`) while `list` and `get` returned labels (`"3 - Low"`, `"Resolved"`). An agent reading from one
and writing to the other would have silently corrupted values. Unified behind a shared `_OUT`
parameter set. Static review missed it; running it did not.

!!! note "Sections 8–10 describe work that now lives on the `bedrock-agentcore` branch"
    The deployment was real and verified. It was moved off `master` in section 11, for the reasons
    recorded there.

## 8. Deployment

First attempt failed on `zip utility not found`. The toolkit gates `direct_code_deploy` behind
`shutil.which("zip")` but packages everything with Python's `zipfile` — the binary is never invoked.
Confirmed by reading the toolkit source rather than guessing.

The first shim, an extensionless shell script, did not fix it: `shutil.which` on Windows resolves
through `PATHEXT`. A `zip.bat` was found immediately.

Deployed successfully as `servicenow_incidents`, endpoint READY.

## 9. Verified against the deployed runtime

Not just a smoke test — the full write lifecycle through SigV4 and the custom header:

```
tools: list_incidents, get_incident, create_incident, update_incident, add_comment, resolve_incident
created:  INC0010002 | state: New | priority: 5 - Planning
comment:  work note landed
journal:  [('work_notes', 'note via AgentCore')]
resolved: INC0010002 -> Resolved | Solution provided
traversal blocked: True
```

## 10. Teardown verified without tearing down

`./teardown.sh --dry-run` confirmed the runtime, both S3 artifacts, and the IAM execution role are
all accounted for, and that CodeBuild cleanup is correctly skipped for `direct_code_deploy`. This
also confirmed the deleted S3 block was genuinely redundant.

## 11. The single-token experiment, and the pivot

The deployed server worked, but only for clients that could SigV4-sign their requests. That is a
short list — Python with an AWS SDK, and Strands. Claude Code, MCP Inspector, Azure AI Foundry, and
the OpenAI Agents SDK all send static headers and cannot sign. Each would have needed a signing
proxy in front.

The tempting fix was to collapse both credentials into one: have AgentCore validate the *ServiceNow*
token directly via a JWT authorizer, so a single `Authorization: Bearer` would satisfy the inbound
layer and be forwarded downstream. ServiceNow's OAuth record has a `Token Format` field with a JWT
option, so this looked plausible.

Most of it checked out:

| Check | Result |
|---|---|
| ServiceNow issues RS256 JWTs | ✅ after flipping Token Format |
| ServiceNow publishes a JWKS at `/oauth_jwks.do` | ✅ verified, public, unauthenticated |
| Token signature validates against that JWKS | ✅ verified locally with PyJWT |
| `iss` / `aud` match the authorizer config | ✅ exact |
| ServiceNow publishes OIDC discovery | ❌ probed 15 paths, none exist |

AgentCore requires a `discoveryUrl` and rejects a bare JWKS URL, so the gap was a single pointer
file. A static discovery document was published to S3 behind CloudFront, declaring ServiceNow as
`issuer` and pointing `jwks_uri` at its JWKS.

Every request came back `403 OAuth authorization failed: Invalid inbound token`. Three variants
were tried — a minimal document, a document with every standard field, and finally the JWKS itself
mirrored onto the same CloudFront host to rule out reachability. All three failed identically.

That isolates the cause: **AgentCore enforces the OIDC Discovery rule that a document's `issuer`
must match the origin it was served from.** A third-party-hosted discovery document for someone
else's issuer is rejected, exactly as the specification requires. The design was not
misconfigured — it was impossible.

The remaining options were an identity provider (Cognito) for the inbound layer, or dropping the
managed runtime. The runtime was what created the problem: it claimed the `Authorization` header,
which forced the second credential, which forced the signing requirement, which excluded most
clients.

So `master` became a plain HTTP MCP server that takes `Authorization: Bearer <token>` and forwards
it. Every MCP client can talk to it, the auth layer is six lines, and the runtime dependencies
dropped to two. The AgentCore deployment moved to `bedrock-agentcore` intact, and the failed
experiment to `jwt-inbound-auth`.

## 12. Onto Lambda, without touching `server.py`

The plain HTTP server needed somewhere to run. The [Lambda Web Adapter](lambda.md) was chosen over a
bare Lambda handler for one reason: the adapter proxies each invocation to a normal HTTP server on
`127.0.0.1:8080`, so `server.py` ships unmodified and the deployment stays a packaging concern
rather than a code concern. A handler would have meant a second entrypoint to keep in sync with the
local one.

Zip and the public adapter layer rather than a container and ECR, for the same reason of doing less:
`uv pip install --python-platform x86_64-manylinux2014` cross-installs Linux wheels, so a deployable
package builds on Windows with no Docker, no registry, and no ARM64 cross-build.

Four things cost real time, all recorded with their symptoms in [AWS Lambda](lambda.md#the-traps):

1. **A public function URL needs two resource-policy statements.** Since October 2025, `AuthType:
   NONE` requires `lambda:InvokeFunction` with `--invoked-via-function-url` alongside
   `lambda:InvokeFunctionUrl`. With only the latter, every request — a bare `GET /` included —
   returns a bare `403` that names nothing.
2. **A Windows-built zip is silently broken.** `run.sh` loses its executable bit and keeps CRLF;
   both surface minutes later as an unexplained cold start, not as an upload error. Built with
   Python's `zipfile` (which can set the mode) and `.gitattributes` pins `*.sh` to LF.
3. **`response_stream` never terminates an empty body.** `notifications/initialized` answers `202`
   with no content and the stream hangs open — curl sat 25 s for 0 bytes. BUFFERED costs nothing
   here, because `stateless_http=True` closes the SSE stream as soon as the one reply is written.
4. **Git Bash rewrote `/aws/lambda/...` into a Windows path.** The log-group delete failed
   validation silently, so teardown reported success and left the log group behind.
   `MSYS_NO_PATHCONV=1` at the top of both scripts, rather than patching the one call.

**Measured and rejected: `--compile-bytecode`.** `/var/task` is read-only, so CPython recompiles the
import graph on every cold container, and precompiling is a genuine 2.5x on `import fastmcp` in
isolation. End to end it made cold start *slower* — 4.33/4.38/4.39 s without it against
4.50/4.55/4.77 s with it, three trials each — because the package goes from 17.2 to 30.6 MB and the
extra download and unzip more than eat the faster import. The microbenchmark and the thing you
actually care about disagreed.

## What generalizes

- **A reviewer who is not the author finds things the author cannot.** Both the header-precedence
  bug and the path traversal were found this way, both before deployment.
- **Running it finds what reading it cannot.** The display-value inconsistency survived two review
  passes and died on first contact with a real instance.
- **When two sources disagree, take the option correct under both.** The header prefix cost nothing
  and removed the disagreement.
- **Read the source before believing an error message.** "zip utility not found" was true and
  irrelevant — the binary is never used.
- **ServiceNow's errors point at the wrong thing.** `access_denied` means MFA; `mandatory field
  Resolution code` means an invalid close code; a 200 can mean the write was silently discarded.
- **Isolate before concluding.** The JWT experiment failed three times; mirroring the JWKS onto the
  same host was what turned "it doesn't work" into "the issuer/origin binding is enforced." One
  more test converted a guess into a fact.
- **The platform was the complexity.** Every awkward decision — the custom header, the precedence
  ordering, the signing requirement, the client exclusion list — traced back to the managed runtime
  claiming one HTTP header. Removing it deleted the whole chain.
