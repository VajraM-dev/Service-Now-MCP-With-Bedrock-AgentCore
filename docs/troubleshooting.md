# Troubleshooting

Every failure actually hit while building and deploying this server, with the diagnosis and the
fix. Symptoms are quoted verbatim so they are searchable.

## ServiceNow

### `access_denied` / `server_error` when minting a token

```json
{"error_description":"access_denied","error":"server_error"}
```

This appeared on the very first `get_token.sh` run using the password (ROPC) grant.

The important discriminator: **a wrong client secret returns `invalid_client`**, so seeing
`access_denied` proves the OAuth application record and `oauth_token.do` are fine — it is the
*user* leg failing. ServiceNow deliberately masks every user-leg failure behind this one generic
response, so the body will never tell you which.

Ranked causes on a modern PDI:

1. **MFA.** PDIs enforce MFA on users since Yokohama. ROPC has nowhere to carry a second factor, so
   the grant is rejected. Most likely cause on a 2026 PDI.
2. **ROPC disabled instance-wide.** The Zurich hardening property
   `glide.oauth.inbound.ropc.grant_type.disabled` (default `false`, often absent from
   `sys_properties` entirely) kills the password grant when set to `true`.
3. **Admin password never actually set.** Launching a PDI from the developer portal signs you in
   via SSO with no password prompt. ROPC is the only path that would notice.
4. **`password_needs_reset = true`** on the user — ROPC cannot render a change-password screen.
5. **`snc_read_only` on the user.** Token issuance *inserts a row into `oauth_credential`*;
   read-only blocks that write, failing at the token step rather than the API step.

!!! tip "Stop guessing — read the log"
    **System Logs → All**, filter `Message` contains `Exception on token flow`. The token after the
    dash is the real reason (`disabled_grant_type`, `invalid_grant`, `invalid_scope`). Set log
    source `com.snc.integration.oauth` to **Debug** first for full detail.

**The fix used here:** switch to the authorization_code flow (`login.py`). The browser handles MFA
and consent natively, sidestepping causes 1 and 2 entirely. This is also the better flow on its own
merits — see [Authentication](authentication.md).

### `Access to unscoped api is not allowed`

```json
{"error":{"message":"User Not Authorized","detail":"Access to unscoped api is not allowed"},"status":"failure"}
```

HTTP 403, with a **valid, freshly minted token**. This was the second failure, and it is misleading:
nothing is wrong with authentication.

The `mcp-client` OAuth record had **Scope Restriction = `Securely scoped`**. The Table API lives in
the global (unscoped) namespace, so a securely-scoped token is structurally forbidden from reaching
it, no matter which roles the user holds.

**Fix:** set **Scope Restriction** to `Broadly scoped` and leave the **Auth Scopes** related list
empty — one row there flips it back to strict allow-list mode. On Zurich the equivalent control is
the *Allow access only to APIs in selected scope* checkbox, which must be unchecked.

!!! warning "Re-mint after changing it"
    The scope is baked into the token at issue time. An existing token stays restricted; you must
    run `login.py` again.

If the fields are missing from the form: right-click the header → Configure → Form Layout, or edit
via `oauth_entity.list`.

### `Failed API level ACL Validation`

HTTP 403 on every Table API call, even as admin. The user is missing the
`snc_platform_rest_api_access` role, which modern releases require *in addition to* table ACLs.
Add it on the user record.

### `Data Policy Exception: The following fields are mandatory: Resolution code`

HTTP 403 from `resolve_incident`. The `close_code` sent is not a valid choice value on that
instance — ServiceNow rejects it as if the field were empty rather than saying "invalid value".

List the real values:

```bash
curl -s -H "Authorization: Bearer $SERVICENOW_TOKEN" \
  "$SERVICENOW_INSTANCE_URL/api/now/table/sys_choice?sysparm_query=name%3Dincident%5Eelement%3Dclose_code&sysparm_fields=value"
```

They differ per instance and per release. See [Tool reference](tools.md) for the values on this PDI.

### Resolve returns HTTP 200 but nothing changed

ServiceNow returns 200 even when a state-model rule silently blocks a transition (New → Closed
directly, for instance). `resolve_incident` guards against this by re-reading `state` from the PATCH
response and raising if it did not land on Resolved. If you see that error, check the instance's
incident state model or the `close_code` validity.

### Work notes and comments come back empty

Journal fields read back as `""` on a normal record GET. They live in `sys_journal_field`, which
`get_incident` queries separately, filtered to `element` in `work_notes,comments`.

That table is ACL-restricted for many non-admin users. The call is wrapped so a denial degrades to
`"journal": "unavailable: ..."` rather than failing the whole read.

## Deployment

### `Direct Code Deploy deployment unavailable (zip utility not found)`

```
❌ Error: Direct Code Deploy deployment unavailable (zip utility not found)
```

The starter toolkit gates `direct_code_deploy` behind `shutil.which("zip")`, but does all packaging
with Python's `zipfile` module — **the binary is never actually invoked**. The check is vestigial.
Git Bash on Windows ships no `zip`, so the gate fires on a machine that is perfectly capable of
deploying.

`deploy.sh` writes a shim onto `PATH` when `zip` is absent.

!!! warning "It must be a `.bat`"
    The first attempt used an extensionless shell script and the error persisted. `shutil.which` on
    Windows resolves through `PATHEXT`, so an extensionless file is invisible to it. `zip.bat` is
    found; `zip` is not.

### `UnicodeEncodeError: 'charmap' codec can't encode '\U0001f680'`

The `agentcore` CLI prints emoji. Under Git Bash the console encoding is cp1252 and Python raises.
Both scripts export `PYTHONIOENCODING=utf-8`.

### Deprecation banner from the starter toolkit

The toolkit prints a notice recommending the npm `@aws/agentcore` CLI. It still works, and needs no
npm or `cdk bootstrap`. Both scripts set `AGENTCORE_SUPPRESS_RECOMMENDATION=1`.

### `ValidationException` on the request header allowlist

AgentCore restricts which header names may be allowlisted. `Authorization` may only be allowlisted
when the runtime has a JWT authorizer — which a SigV4 runtime does not — and plain custom names are
not reliably accepted. The toolkit performs **no client-side validation**, so an invalid name passes
straight through to `CreateAgentRuntime` and fails there.

Use the `X-Amzn-Bedrock-AgentCore-Runtime-Custom-*` prefix, which is always permitted.

### Runtime name rejected

AgentCore runtime names must match `[a-zA-Z][a-zA-Z0-9_]{0,47}` — underscores allowed, **hyphens
not**. Hence `servicenow_incidents`, not `servicenow-incidents`.

### Teardown aborts silently, leaving files behind

Fixed, but worth understanding. The log-group cleanup is a pipeline ending in `grep .`, which exits
`1` when there are no log groups. Under `set -euo pipefail` that aborted the whole script before the
cleanup lines ran — so a second teardown appeared to do nothing. The `|| true` has to be on the
**pipeline**, not inside the loop body.

## MCP client

### `Mcp-Session-Id` and cold starts

AgentCore generates a session id and injects it into the request. The server must not reject one it
did not issue — `stateless_http=True` handles this. AgentCore also uses that id for microVM
stickiness, so a client that drops it gets a cold start on every request.

### Session close behaviour

MCP clients send a `DELETE` to the session endpoint when closing. Every AWS AgentCore sample passes
`terminate_on_close=False` to suppress it, and this project follows suit.

!!! note "Unverified"
    No AWS documentation states *why*. The convention is universal in their samples, but the claim
    that AgentCore rejects the DELETE is inference, not a cited fact — it was not tested here.

### `-32005 RetryableConflictException`

Arrives as **HTTP 200** with a JSON-RPC error body, so MCP clients will not auto-retry it. Inspect
the body and back off if you hit it.

### Errors arrive as SSE, not JSON

Responses come back as `event: message` / `data: {...}` frames when `Accept` includes
`text/event-stream`. A tool failure is a normal 200 response with `"isError": true` in the result —
not an HTTP error status.
