# Authentication

Two independent layers, and they answer different questions. Keep them separate in your head —
most of the confusion in this design comes from collapsing them.

| Layer | Question it answers | Mechanism |
| --- | --- | --- |
| AgentCore inbound | *Who may call the MCP server?* | AWS IAM SigV4 |
| ServiceNow | *What may that caller do once inside?* | Caller-supplied bearer token, forwarded verbatim |

Passing layer 1 gets you a connection and nothing else. Every tool call still has to survive the
ACLs of whatever ServiceNow user the token belongs to.

## Layer 1 — AgentCore inbound

The runtime uses **IAM SigV4**. Callers sign their requests with AWS credentials against service
name `bedrock-agentcore`; AgentCore verifies the signature and the caller's IAM policy before the
request reaches the container.

Chosen over the JWT authorizer because JWT means standing up Cognito or another OIDC provider —
a whole identity system to answer a question IAM already answers for anyone who can invoke the
runtime.

!!! note
    A runtime is configured with **either** SigV4 **or** a JWT authorizer. Never both. This choice
    is what forces the header design below.

## Layer 2 — ServiceNow

Pure credential passthrough. `_token()` reads the bearer token off the incoming request headers
and `_call()` puts it straight onto the outbound ServiceNow request:

```python
headers={"Authorization": f"Bearer {_token()}", "Accept": "application/json"}
```

The server never stores, caches, refreshes, or mints credentials. There is no OAuth client in the
container, no client secret, no token store, no refresh loop. It knows one thing about ServiceNow:
`SERVICENOW_INSTANCE_URL`.

Consequences worth stating plainly:

- Every call runs as the token's owner. Authorization is ServiceNow's ACLs, not ours — we have no
  permission model to get wrong.
- Token lifetime is the caller's problem. An expired token produces a `401` from ServiceNow,
  surfaced as `ServiceNow 401: ...`. The server will not renew it.
- Two callers with different tokens get different results from the same tool. That is correct.

## The header collision

This is the subtlest part of the design, and the reason for the long header name.

On a deployed runtime, the `Authorization` header is already spoken for — it carries the SigV4
signature (`AWS4-HMAC-SHA256 Credential=...`). It cannot also carry the ServiceNow token.

The obvious fix — send the token in a custom header — runs into AgentCore's forwarding rules:

- AgentCore forwards a custom header to the container only if it is listed in
  `requestHeaderConfiguration.requestHeaderAllowlist`.
- `Authorization` may be allowlisted **only** when the runtime has a JWT authorizer. A SigV4
  runtime cannot allowlist it, by design — it owns that header.
- Headers prefixed `X-Amzn-Bedrock-AgentCore-Runtime-Custom-*` are the one form guaranteed to be
  forwarded through.

So the token travels as:

```
X-Amzn-Bedrock-AgentCore-Runtime-Custom-ServiceNow-Token: Bearer <token>
```

allowlisted at `agentcore configure` time. Locally there is no SigV4 in play, so plain
`Authorization: Bearer <token>` works and is what you will actually type.

### Precedence in `_token()`

```python
raw = (h.get("x-amzn-bedrock-agentcore-runtime-custom-servicenow-token")
       or h.get("authorization", ""))
if raw.startswith("AWS4-"):
    raw = ""  # SigV4 signature, not a ServiceNow token
token = raw[7:] if raw.lower().startswith("bearer ") else raw
```

1. **Custom header first.** The order is load-bearing. On a deployed runtime `Authorization` is
   *always* populated — with the SigV4 signature. Check it first and the server would read that
   signature as the ServiceNow token, forward it to ServiceNow, and every call would `401`, in a
   way that looks like a token problem rather than a precedence bug.
2. **`Authorization` second.** The local path, where nothing else is competing for the header.
3. **`AWS4-` guard.** Belt and braces: if a SigV4 signature does reach the fallback, it is
   discarded rather than forwarded. The caller then gets the explicit "Missing token" error
   instead of a confusing `401` from ServiceNow.

The `Bearer ` prefix is optional in either header — stripped if present, taken as-is if not.

!!! note "Why `include={\"authorization\"}`"
    FastMCP's `get_http_headers()` strips `Authorization` by default; `include` puts it back. The
    custom header is not filtered and needs no mention there.

## Token acquisition

Both helpers are **local developer tools**. Neither is part of the server, neither ships in the
container, and the server never performs an OAuth flow of any kind.

### `login.py` — authorization_code (preferred)

Stdlib only. In order:

1. Generates a random `state` with `secrets.token_urlsafe(16)`.
2. Opens `{INSTANCE}/oauth_auth.do?response_type=code&client_id=...&redirect_uri=http://localhost:8765/callback&state=...`
   in the browser.
3. Runs a one-shot `http.server` handler on `127.0.0.1:8765` and blocks until a request with a
   `code` arrives (stray requests such as favicon get a 404 and are ignored).
4. **Verifies `state` matches.** A mismatch returns HTTP 400 and aborts the process — this is the
   CSRF guard; without it an attacker-supplied code could be injected into your session.
5. POSTs `grant_type=authorization_code` with the code, redirect URI, client ID and secret to
   `{INSTANCE}/oauth_token.do`.
6. Prints `export SERVICENOW_TOKEN=...` on stdout and the lifetime on stderr, so
   `eval "$(...)"` is clean.

You authenticate on ServiceNow's own login page. Your password never touches this machine, and MFA
works because the browser is handling it.

### `get_token.sh` — password grant (fallback)

Prompts for username and password (or takes `SN_USERNAME` / `SN_PASSWORD` from `.env`), posts
`grant_type=password` to the same `/oauth_token.do`, and exports the same variable. Credentials
are prompted, never stored.

It fails on most modern PDIs — see
[why the password grant often fails](servicenow-setup.md#why-the-password-grant-often-fails-on-a-modern-pdi).

## Security properties

- **No credentials at rest.** The container holds no ServiceNow client ID, secret, username, or
  token. Compromising the container yields no standing access to ServiceNow.
- **Blast radius bounded by the ServiceNow user's ACLs.** The server adds no privilege of its own.
  Give the integration user `itil` + `snc_platform_rest_api_access` and nothing more, and that is
  the exact ceiling of what any caller can do through it.
- **The token only ever travels in a header** — never in a URL or query string. It cannot leak
  into ServiceNow's request logs, browser history, or a `Referer`, and it does not appear in the
  `ValueError` messages the tools raise on failure.
- **Path inputs are validated at the boundary.** `_sys_id()` accepts only `INC\d+` or a 32-char
  hex sys_id, because that value lands in a URL path — anything looser lets a caller walk out of
  the incident table.

!!! warning "Never log request headers"
    A bearer credential in a custom header is forwarded verbatim to the container. Any middleware,
    debug handler, or traceback that dumps headers writes a live ServiceNow token to your logs.
    Log header *names* if you must; never values.
