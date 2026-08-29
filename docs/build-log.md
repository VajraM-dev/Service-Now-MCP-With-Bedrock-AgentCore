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
