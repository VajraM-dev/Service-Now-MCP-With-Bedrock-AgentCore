# Authentication

The server holds no credentials. The caller's ServiceNow OAuth token arrives in `Authorization:
Bearer …` and is forwarded verbatim to the Table API. That is the whole model.

## Credential passthrough

`_token()` reads the bearer token off the incoming request; `_call()` puts it straight onto the
outbound ServiceNow request:

```python
headers={"Authorization": f"Bearer {_token()}", "Accept": "application/json"}
```

Nothing is stored, cached, refreshed, or minted. There is no OAuth client in the server, no client
secret, no token store, no refresh loop. It knows one thing about ServiceNow:
`SERVICENOW_INSTANCE_URL`.

Consequences worth stating plainly:

- **Every call runs as the token's owner.** Authorization is ServiceNow's ACLs, not ours — we have
  no permission model to get wrong.
- **Token lifetime is the caller's problem.** An expired token produces a `401` from ServiceNow,
  surfaced as `ServiceNow 401: ...`. The server will not renew it.
- **Two callers with different tokens get different results from the same tool.** That is correct.

## `_token()`

```python
def _token() -> str:
    # FastMCP drops Authorization by default; `include` puts it back.
    raw = get_http_headers(include={"authorization"}).get("authorization", "")
    token = raw[7:] if raw.lower().startswith("bearer ") else raw
    if not token:
        raise ValueError("Missing token. Send Authorization: Bearer <servicenow-oauth-token>.")
    return token
```

Three things are load-bearing:

1. **`include={"authorization"}`.** FastMCP's `get_http_headers()` excludes `Authorization` from its
   result by default, on the assumption that it belongs to the framework's own auth. Without
   `include`, the lookup silently returns `""` and every call fails with "Missing token".

    !!! warning "`include` is a de-exclusion list, not a whitelist"
        Naming `authorization` does **not** restrict the result to that one header — it removes it
        from the default exclusion set. Every other header still comes through. Do not read
        `include={"authorization"}` as "only this header", and do not assume adding a name there
        filters anything out.

2. **The `Bearer ` prefix is optional.** Stripped case-insensitively if present, taken as-is if not,
   so a caller that sends a bare token still works.

3. **A missing token raises before any network call**, with the exact string
   `Missing token. Send Authorization: Bearer <servicenow-oauth-token>.` — an explicit, greppable
   error instead of an anonymous request that comes back as a confusing ServiceNow `401`.

## Token acquisition

Both helpers are **local developer tools**. Neither is part of the server, neither ships in the
image, and the server never performs an OAuth flow of any kind.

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

## No inbound auth

**The server implements no authentication of its own.** It does not check who is calling. Any
request that reaches the port gets a session and can invoke tools; an invalid or absent token
simply fails downstream at ServiceNow.

What that buys you:

- No second identity system to run, and no permission model of ours to get wrong. The only
  authorization boundary is ServiceNow's, and it is enforced on every single call.
- No request can reach data without a token ServiceNow accepts. There is nothing to leak by
  connecting.

What it does **not** buy you:

- **A publicly exposed instance is an open proxy.** Anyone can point it at your instance with their
  own stolen or otherwise-obtained token — the server will happily forward it. It also becomes a
  DoS surface: unauthenticated callers can force outbound requests to your instance and burn its
  rate limits, even though none of them can read a record.

So: run it behind a private network, a VPN, or a gateway that authenticates callers. That is a
deployment decision, deliberately left outside the server. The general treatment — including what
happens when an inbound layer wants `Authorization` for itself — is in
[Downstream credential passthrough](downstream-auth.md).

This branch's own deploy takes the opposite option on purpose: the Lambda function URL is
`AuthType: NONE`, public, with no gateway in front. The reasoning, and the CloudFront escape hatch,
are in [AWS Lambda → Auth posture](lambda.md#auth-posture).

!!! note "Worked example of the header collision"
    The `bedrock-agentcore` git branch deploys this server behind an inbound layer (AWS IAM SigV4)
    that occupies the `Authorization` header, forcing the downstream ServiceNow token onto a
    dedicated custom header. That branch carries its own deployment and inbound-auth docs.

## Security properties

- **No credentials at rest.** The server holds no ServiceNow client ID, secret, username, or token.
  Compromising it yields no standing access to ServiceNow.
- **Blast radius bounded by the ServiceNow user's ACLs.** The server adds no privilege of its own.
  Give the integration user `itil` + `snc_platform_rest_api_access` and nothing more, and that is
  the exact ceiling of what any caller can do through it.
- **The token only ever travels in a header** — never in a URL or query string. It cannot leak into
  ServiceNow's request logs, browser history, or a `Referer`, and it does not appear in the
  `ValueError` messages the tools raise on failure.
- **Path inputs are validated at the boundary.** `_sys_id()` accepts only `INC\d+` or a 32-char hex
  sys_id, because that value lands in a URL path — anything looser lets a caller walk out of the
  incident table.

!!! warning "Never log request headers"
    A live bearer credential is in every inbound request. Any middleware, debug handler, or
    traceback that dumps headers writes a working ServiceNow token to your logs. Log header *names*
    if you must; never values.
