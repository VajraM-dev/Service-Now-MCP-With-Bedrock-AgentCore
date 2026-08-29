# Troubleshooting

Every failure actually hit while building and running this server, with the diagnosis and the fix.
Symptoms are quoted verbatim so they are searchable.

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

## MCP client

### 404 when connecting to `http://localhost:8000`

The MCP endpoint is `/mcp`, not the root. `mcp.run(..., path="/mcp")` mounts it there, and nothing
is served at `/`. Point clients and curl at `http://localhost:8000/mcp`; `MCP_URL` in
`test_client.py` already defaults to the full path.

### `Missing token. Send Authorization: Bearer <servicenow-oauth-token>.`

The `Authorization` header was absent or blank. `_token()` raises before any network call, so this
is a tool error (HTTP 200, `"isError": true`), not a `401`.

Two causes worth separating: the client genuinely sent no header, or a proxy in front of the server
stripped it. If you are certain you sent one, check the hop in between — many gateways consume
`Authorization` for their own inbound auth. See [Authentication](authentication.md).

### Errors arrive as SSE, not JSON

Responses come back as `event: message` / `data: {...}` frames when `Accept` includes
`text/event-stream`. A tool failure is a normal 200 response with `"isError": true` in the result —
not an HTTP error status. `jq` on the raw body returns nothing; strip the `data: ` prefix first.

## Deployment

Lambda deployment failures live in [AWS Lambda → The traps](lambda.md#the-traps), one home only.
Look there for `403 AccessDeniedException` on a public function URL,
`cannot execute: required file not found` from a Windows-built zip, a request that hangs on an
empty `202`, and a log group that survives teardown.

AgentCore Runtime issues (the zip shim, `PYTHONIOENCODING`, the header allowlist
`ValidationException`, runtime name constraints) are documented on the `bedrock-agentcore` branch.
