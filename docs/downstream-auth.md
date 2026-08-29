# Downstream credential passthrough

A pattern for MCP servers that call a downstream API **as the end user**, forwarding the caller's
credential instead of holding one of their own.

ServiceNow is the worked example on this site, and every code block below is real code from
`server.py`. But nothing here is ServiceNow-specific. If you are building an MCP server in front of
Jira, GitHub, Salesforce, Workday, or an internal service that already knows who your users are,
this is the same problem with a different base URL.

For how this project's specific choices came out, see [Authentication](authentication.md); for the
options that were rejected on the way, see [Decisions](decisions.md).

## The problem

Your MCP server calls an API. That API wants a credential. Someone has to decide *whose*
permissions apply to the call — and there are only three answers.

### (a) A stored service account

One credential, held by the server, used for every caller.

- **Cost: the confused deputy.** The server holds more authority than most of its callers. A user
  who could not read a record directly can now read it through your tool, because the service
  account can. The MCP tool surface becomes your entire authorization model, and you will get it
  wrong — every filter you forget is a privilege escalation.
- **Cost: audit-trail collapse.** Downstream, every write is attributed to `svc-mcp-integration`.
  Who resolved that incident? Who closed that Jira ticket? The answer is "the robot". Reconstructing
  the real actor means correlating your logs with theirs, assuming you logged enough.
- **When it is right:** when the MCP server *is* the authorization boundary. If the downstream
  system has no meaningful per-user model (a warehouse, an internal service with one API key, a
  vendor API billed per-org), you are not inheriting anything by forwarding. Own it explicitly:
  authorize at the tool layer, log the caller identity yourself, and accept that you built a
  permission model.

### (b) Per-user credentials stored server-side

A token vault: the server holds a credential per user and looks it up by caller identity.

- Correct permissions and a correct audit trail — this is what an OAuth-integrated SaaS product
  does, and it is a legitimate answer.
- **Cost: you are now running a secret store.** Encryption at rest, key management, per-user refresh
  loops, revocation on offboarding, expiry backfill, and a database whose compromise hands over
  every user's downstream access at once. That is a real, ongoing operational commitment, not a
  feature you add in an afternoon.
- **When it is right:** when calls must happen without a live caller — scheduled jobs, webhooks,
  background reconciliation. Passthrough structurally cannot do this: no request, no credential.

### (c) Passthrough

The caller supplies their own downstream credential on every request; the server forwards it and
stores nothing.

- Permissions and audit trail are inherited from the downstream system for free. You have no
  permission model to get wrong because you have no permission model. A compromised server yields
  zero standing access — there is nothing at rest to steal.
- **Cost: token lifetime moves to the caller.** ServiceNow OAuth tokens are 30 minutes on a default
  PDI. Your server will not refresh them; it will return a `401` and the caller must deal with it.
- **Cost: caller complexity.** Every client must acquire, hold, and renew a downstream credential
  and attach it to each call — plus your inbound credential, separately. That is genuinely more work
  for whoever integrates with you, and you should say so in your README.
- **When it is right:** when the downstream system already has per-user authorization you want to
  inherit. ServiceNow ACLs, Jira project permissions, GitHub repo scopes, Salesforce sharing rules,
  Workday security groups — these took someone years to get right. Inherit them.

!!! tip "The deciding question"
    Not "which is most secure" — ask **where authorization already lives**. If the downstream system
    is the authority on who may do what, passthrough inherits it. If it isn't, passthrough forwards
    a credential that answers nothing and you need a real model of your own.

## The two-layer model

Every deployed MCP server using passthrough has **two independent authentication layers**, and
almost every confusing bug in this design comes from conflating them.

| | Inbound | Downstream |
| --- | --- | --- |
| Question | May you call this MCP server at all? | What may you do once you are in? |
| Enforced by | The platform: IAM SigV4, a JWT authorizer, mTLS, an API gateway, a VPC | The downstream API's own authorization |
| Credential | AWS SigV4 signature, OIDC bearer, client cert | The user's downstream token |
| Failure looks like | `403` before your code runs; nothing in your logs | Your tool raises, or the API returns `401`/`403` |
| Who fixes it | Your platform/IAM owner | The user, or their downstream admin |
| In this project | AgentCore IAM SigV4 | ServiceNow OAuth token in a header |

Passing layer one gets you a TCP connection and nothing else. Every tool call still has to survive
the downstream ACLs of whatever user the forwarded token belongs to.

Debug them separately, in order. A `403` that never reaches your container is not a token problem
however much it looks like one — and if you cannot tell which layer failed from the error, that is
the first thing to fix.

## The header collision

This is the crux, and the part that will cost you an afternoon if nobody warns you.

**Whatever your inbound auth is, it probably wants the `Authorization` header.**

- AWS SigV4 puts the signature there (`AWS4-HMAC-SHA256 Credential=...`).
- A JWT authorizer expects the bearer token there.
- An API gateway may validate, rewrite, or strip it before your code sees anything.
- mTLS is the happy exception — it lives in the TLS handshake and leaves the header alone.

So the downstream credential usually **cannot** travel in `Authorization` on a deployed server —
even though that is the obvious place for it, and the place where it works perfectly on your laptop.
The trap is precisely that: it works locally, and breaks on deploy in a way that reads like a
credential problem rather than a plumbing one.

Four rules follow.

### 1. Pick a dedicated header, and check it first

Give the downstream credential a header of its own and check it **before** `Authorization` in your
precedence order. The order is load-bearing, not stylistic: on a deployed runtime `Authorization` is
*always* populated with the inbound credential. Check it first and you will forward an AWS signature
to ServiceNow and get a `401` that looks like a bad token.

### 2. Fall back to `Authorization` for local development

Locally there is no inbound auth in play, so `Authorization: Bearer <token>` is free and is what you
will actually type in `curl`. Supporting both keeps **one code path** for both environments — no
`if DEPLOYED:` branch, which is the branch that only ever gets exercised in production.

### 3. Explicitly reject the inbound credential

If the inbound scheme has a recognizable shape, check for it and discard it. SigV4 always begins
`AWS4-`:

```python
if raw.startswith("AWS4-"):
    raw = ""  # SigV4 signature, not a ServiceNow token
```

Generalize: a JWT is three base64url segments separated by dots; an inbound bearer from your own
issuer has a known `iss`. You are not doing security here — the platform already validated it — you
are converting a *confusing* failure (downstream `401`, wrong-looking) into a *clear* one ("missing
token", right-looking). That is worth three lines.

### 4. Find your platform's header allowlist

!!! warning "Your platform strips unknown headers by default"
    Managed runtimes forward a conservative header set and drop the rest silently. Your custom
    header arrives as `None` and there is no log line explaining why. **Find the allowlist mechanism
    before you write the tool.**

    On Bedrock AgentCore it is `requestHeaderConfiguration.requestHeaderAllowlist`, and the name
    must be `Authorization` (JWT-authorizer runtimes only) or carry the
    `X-Amzn-Bedrock-AgentCore-Runtime-Custom-*` prefix — hence this project's long header name.

    Other platforms have equivalents you must go and read: API Gateway HTTP API request parameter
    mappings, ALB and CloudFront header forwarding policies, Cloud Run and Cloud Functions ingress
    rules, an nginx or Envoy filter that drops unknown headers, a service mesh sidecar. Assume
    stripping until you have proof otherwise.

### The function

```python
def _token() -> str:
    h = get_http_headers(include={"authorization"})
    # Deployed, the token rides the custom header (Authorization holds the SigV4 signature).
    # Locally, plain Authorization: Bearer works.
    raw = (h.get("x-amzn-bedrock-agentcore-runtime-custom-servicenow-token")
           or h.get("authorization", ""))
    if raw.startswith("AWS4-"):
        raw = ""  # SigV4 signature, not a ServiceNow token
    token = raw[7:] if raw.lower().startswith("bearer ") else raw
    if not token:
        raise ValueError("Missing token. Send Authorization: Bearer <token>, or "
                         "X-Amzn-Bedrock-AgentCore-Runtime-Custom-ServiceNow-Token on AgentCore.")
    return token
```

Line by line, because each one is answering something above:

1. `include={"authorization"}` — FastMCP strips `Authorization` by default. Without this the local
   path silently never works. See the next section; this argument is more subtle than it looks.
2. Header keys are **lowercase**. `h.get("X-Amzn-...")` returns `None` forever and you will stare at
   it. This is a property of the framework, not of HTTP.
3. **Custom header first** (rule 1). Deployed, `Authorization` is occupied.
4. **`Authorization` second** (rule 2), defaulting to `""` so the code below never sees `None`.
5. **`AWS4-` guard** (rule 3) — belt and braces for the case where a signature reaches the fallback.
6. `Bearer ` prefix stripped if present, taken as-is if not. Callers will send it both ways; accept
   both rather than documenting a distinction nobody will read.
7. **Explicit failure naming both headers.** See [Failing safely](#failing-safely).

## Reading headers in FastMCP

```python
from fastmcp.server.dependencies import get_http_headers
```

Four facts that matter, all of which will otherwise cost you time:

**Keys are lowercased.** Always match lowercase, regardless of how the client sent it.

**`authorization` is excluded by default.** The default exclusion set covers hop-by-hop and
problem headers — `host`, `content-length`, `content-type`, `connection`, `transfer-encoding`,
`upgrade`, `te`, `keep-alive`, `expect`, `accept`, `authorization`, the `proxy-*` family, and
`mcp-session-id` — because forwarding them blindly to a downstream service breaks things. To see
`Authorization` you must ask for it.

!!! danger "`include` is a de-exclusion list, not a whitelist"
    This is the easy misreading. `include={"authorization"}` does **not** restrict you to the
    `Authorization` header — it *subtracts* from the default exclusion set. Every other header is
    still returned. The implementation is literally `exclude_headers -= include`.

    Consequence: your custom header needs no mention in `include` and is already present. And if you
    were relying on `include` to limit what your code can see, it does not do that.

**It returns `{}` outside an HTTP context rather than raising.** Safe to call unconditionally — from
a stdio-transport run, a unit test, anywhere. `get_http_request()` behaves differently and raises
`RuntimeError`; `get_http_headers` swallows exactly that and returns an empty dict. Prefer the
headers helper unless you genuinely need the request object.

**Context propagates into worker threads.** FastMCP runs synchronous tools in a worker thread by
default, which reasonably raises the question of whether a `ContextVar`-backed lookup still resolves.
It does — this project verified it empirically, with sync tools calling `_token()` through the worker
thread on a live deployment. You do not need `async def` on every tool to read headers.

## Making it stateless

```python
mcp.run(transport="http", host="0.0.0.0", port=..., path="/mcp", stateless_http=True)
```

`stateless_http=True` is a correctness requirement for passthrough, not a performance tuning knob.

With a long-lived session, request context can be captured at session-establishment time. A tool
invoked later may then observe the **first** request's headers rather than the current request's.
For most servers that is a curiosity. When the header carries a per-user credential it is a
cross-user data leak: user A opens a session, user B's call runs inside it, and B's tool call
executes against ServiceNow as A. The failure is silent, produces plausible-looking data, and will
not appear in any test with one user.

The rule generalizes: **any per-request credential must be read per request.** Never cache it on the
server object, in a module global, or in a client instance. If a value can differ between two
callers, it cannot live outside the request.

Stateless mode also drops session affinity as a deployment requirement — any replica can serve any
request, so you can scale horizontally behind a plain load balancer with no sticky sessions.

## Failing safely

### Name both headers in the error

```python
raise ValueError("Missing token. Send Authorization: Bearer <token>, or "
                 "X-Amzn-Bedrock-AgentCore-Runtime-Custom-ServiceNow-Token on AgentCore.")
```

A missing or unforwarded credential is the single most common integration failure with this pattern,
and it is what a stripped header looks like from inside your code. "Unauthorized" costs the
integrator hours. Naming both accepted headers turns it into a thirty-second fix — they will
immediately see which one they should be sending and check their allowlist.

### Never log headers

!!! danger "Platform sample code logs the whole header dict"
    You will find `print(dict(request.headers))` in more than one getting-started guide, and it is a
    reasonable thing to write when the only header is a signature the platform already validated. In
    a passthrough server that same line writes a **live downstream credential** to CloudWatch, where
    it will sit for the retention period, readable by everyone with log access.

    The credential is forwarded verbatim into your process. Log header *names* if you must debug
    forwarding; never values. Audit your middleware, your exception handlers, and anything a
    framework installed for you.

### Header only — never a URL or query string

A credential in a query string leaks into the downstream server's access logs, your own access logs,
proxy logs, browser history, and `Referer` headers. Some APIs still accept `?access_token=` for
convenience. Do not use it. `_call()` puts the credential in a header and nowhere else:

```python
headers={"Authorization": f"Bearer {_token()}", "Accept": "application/json"}
```

This also keeps it out of tracebacks: Python's traceback formatter does not dump frame locals, and
the token never appears in a URL that would be echoed back in an error message.

### Validate caller-supplied values that reach a downstream URL

Passthrough hands you a token, not safety. The tool arguments are LLM-supplied, from text an
attacker may have influenced, and anything landing in a downstream URL path is a path-traversal
target — `../` segments get normalized by the HTTP client and you end up calling a different
endpoint than the one your tool claims to expose.

`_sys_id()` is the example: it accepts only `INC\d+` or a 32-character hex sys_id and rejects
everything else, because without it `update_incident("../sys_user/<sid>", …)` PATCHes an arbitrary
table. See [Decisions](decisions.md#strict-validation-on-the-incident-identifier) for the full
reasoning.

The general rule: **validate identifiers with an allowlist regex at the boundary, before
interpolation.** Downstream ACLs are a weak backstop — integration tokens usually carry broad
rights, which is exactly why they were issued.

## Applying this to another API

To point this server at Jira, GitHub, Salesforce, Workday, or an internal service, five things
change:

1. **The base URL environment variable.** `SERVICENOW_INSTANCE_URL` becomes
   `JIRA_BASE_URL`, `GITHUB_API_URL`, whatever. Keep reading it from the environment — see
   [Decisions](decisions.md#-env-file-rather-than-dotenv-in-the-server).
2. **The auth header format in `_call()`.** Not every API uses `Bearer`. GitHub's REST API accepts
   `Authorization: token <pat>` as well as `Bearer` for fine-grained tokens; Jira Cloud with an API
   token wants HTTP Basic (`base64(email:token)`), not Bearer; Salesforce and Workday are Bearer;
   plenty of internal services use a bespoke `X-Api-Key`. Check the actual docs — this is a one-line
   change that produces a `401` if you guess wrong.
3. **The custom header name.** Same shape, different name, and re-check it against your platform's
   allowlist rules.
4. **The tool set.** Six incident tools become six issue tools, six record tools, whatever the
   domain is.
5. **The identifier validation regex.** `INC\d+|[0-9a-f]{32}` becomes `[A-Z][A-Z0-9]+-\d+` for a
   Jira key, an owner/repo pattern for GitHub, an 15-or-18-character alphanumeric for a Salesforce
   ID. Keep it strict, keep it an allowlist, keep it at the boundary.

What does **not** change:

- The two-layer model, and the discipline of debugging the layers separately.
- Header precedence: custom header first, `Authorization` as the local fallback, inbound scheme
  explicitly rejected.
- Finding and configuring your platform's header allowlist before anything works.
- `stateless_http=True`.
- Reading the credential per request, never caching it.
- Never logging headers; header-only transport; validating anything that reaches a URL path.

That list is the pattern. The rest is one API's vocabulary.
