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
  and attach it to each call. That is genuinely more work for whoever integrates with you, and you
  should say so in your README.
- **When it is right:** when the downstream system already has per-user authorization you want to
  inherit. ServiceNow ACLs, Jira project permissions, GitHub repo scopes, Salesforce sharing rules,
  Workday security groups — these took someone years to get right. Inherit them.

!!! tip "The deciding question"
    Not "which is most secure" — ask **where authorization already lives**. If the downstream system
    is the authority on who may do what, passthrough inherits it. If it isn't, passthrough forwards
    a credential that answers nothing and you need a real model of your own.

## The two-layer model

Two questions exist for any deployed MCP server, and almost every confusing bug in this design comes
from conflating them.

| | Inbound | Downstream |
| --- | --- | --- |
| Question | May you call this MCP server at all? | What may you do once you are in? |
| Enforced by | Whatever sits in front: a gateway, mTLS, a JWT authorizer, a VPC, a firewall | The downstream API's own authorization |
| Credential | Whatever that layer wants | The user's downstream token |
| Failure looks like | `401`/`403` before your code runs; nothing in your logs | Your tool raises, or the API returns `401`/`403` |
| Who fixes it | Whoever owns the front door | The user, or their downstream admin |
| In this project | **nothing — deliberately unauthenticated** | ServiceNow OAuth token in `Authorization` |

This server implements only the second layer. There is no inbound check anywhere in `server.py`: it
accepts any TCP connection that reaches it and delegates the entire authorization decision to
ServiceNow's ACLs.

**When that is legitimate.** The downstream credential *is* the authorization. A caller with no
token gets a `ValueError` before any HTTP call goes out; a caller with a garbage token gets a
ServiceNow `401`; a caller with a real token gets exactly the records that user could have fetched
from the Table API directly. The server grants nothing it did not receive, so there is no authority
here to steal. An inbound layer would be re-implementing a decision ServiceNow already makes better.

**When it is not enough.** Authorization is not the only reason to guard a door.

- An open endpoint is a **free proxy**: anyone can bounce traffic off your infrastructure at your
  instance, from your IP, with your rate limits.
- It is a **DoS surface**. Every unauthenticated request still costs you a process, a socket, and
  usually a downstream round trip — `_sys_id()` resolves an INC number by calling ServiceNow *before*
  anything is authorized. A flood of failing calls is still a flood.
- Without **TLS** the credential is on the wire in plaintext, which converts "the caller holds their
  own token" from a feature into a liability.

So: no inbound *authorization*, but you still want a network boundary (VPC, private ingress, an IP
allowlist), rate limiting in front, and HTTPS terminated before the process. Those are deployment
concerns, not code — see [Deploying it](building.md#deploying-it).

Debug the two layers separately, in order. A `403` that never reaches your process is not a token
problem however much it looks like one — and if you cannot tell which layer failed from the error,
that is the first thing to fix.

## `Authorization` is available here

The downstream credential travels in the obvious place:

```
Authorization: Bearer <servicenow-oauth-token>
```

That works because nothing else is competing for the header. No inbound scheme, no gateway, no
signature — the one credential in the request is the one going downstream. Which makes `_token()`
six lines:

```python
def _token() -> str:
    # FastMCP drops Authorization by default; `include` puts it back.
    raw = get_http_headers(include={"authorization"}).get("authorization", "")
    token = raw[7:] if raw.lower().startswith("bearer ") else raw
    if not token:
        raise ValueError("Missing token. Send Authorization: Bearer <servicenow-oauth-token>.")
    return token
```

Three things in there are less obvious than they look:

1. `include={"authorization"}` — FastMCP strips `Authorization` by default. Without this argument
   the function silently never works. See [Reading headers in FastMCP](#reading-headers-in-fastmcp);
   the argument does not mean what the name suggests.
2. Header keys are **lowercase**. `h.get("Authorization")` returns `None` forever and you will stare
   at it. That is a property of the framework, not of HTTP.
3. The `Bearer ` prefix is stripped if present and the value taken as-is if not. Callers will send it
   both ways; accept both rather than documenting a distinction nobody will read.

## When `Authorization` is already taken

Put this server behind anything that authenticates inbound and the header stops being free. That
layer will almost always claim it:

- An API gateway with its own bearer token expects it there.
- A JWT authorizer expects the OIDC token there.
- AWS SigV4 puts the signature there (`AWS4-HMAC-SHA256 Credential=...`).
- A gateway may validate, rewrite, or strip it before your code sees anything.
- mTLS is the happy exception — it lives in the TLS handshake and leaves the header alone.

The trap is that the collision only appears on deploy. `Authorization: Bearer <servicenow-token>`
works perfectly on your laptop, then breaks behind the gateway in a way that reads like a credential
problem rather than a plumbing one — because what arrives at ServiceNow *is* a credential, just the
wrong one.

The general rule when it happens:

**Move the downstream credential to a dedicated header, and check that header FIRST, falling back to
`Authorization`.**

```python
raw = (h.get("x-servicenow-token") or h.get("authorization", ""))
```

The order is load-bearing, not stylistic. Behind an inbound layer `Authorization` is *always*
populated with the inbound credential, so checking it first forwards a gateway token to ServiceNow
and produces a `401` that looks like a bad ServiceNow token. Keeping `Authorization` as the fallback
means **one code path** for local and deployed — no `if DEPLOYED:` branch, which is the branch that
only ever gets exercised in production.

Two things go with it:

- **Reject the inbound credential explicitly** if it has a recognizable shape. SigV4 always begins
  `AWS4-`; a JWT is three base64url segments separated by dots; a bearer from your own issuer has a
  known `iss`. You are not doing security here — the front door already validated it — you are
  converting a *confusing* failure (downstream `401`, wrong-looking) into a *clear* one ("missing
  token", right-looking). Worth three lines.
- **Find your platform's header allowlist before you write the tool.**

!!! warning "Managed platforms strip unknown headers by default"
    Managed runtimes forward a conservative header set and drop the rest silently. Your custom header
    arrives as `None` and there is no log line explaining why.

    Every layer has its own mechanism you must go and read: API Gateway HTTP API request parameter
    mappings, ALB and CloudFront header forwarding policies, Cloud Run ingress rules, an nginx or
    Envoy filter that drops unknown headers, a service mesh sidecar. Assume stripping until you have
    proof otherwise. Some platforms also constrain the *name* — a required prefix, or only
    `Authorization` permitted — which decides your header name for you.

!!! note "A worked example lives in git"
    The `bedrock-agentcore` branch of this repo runs exactly this collision: AgentCore Runtime takes
    `Authorization` for IAM SigV4, so the ServiceNow token moves to
    `X-Amzn-Bedrock-AgentCore-Runtime-Custom-ServiceNow-Token` — a name dictated by the platform's
    allowlist rules — with `Authorization` kept as the local fallback and an `AWS4-` guard on it.
    Read the branch's `_token()` and its deployment docs if you are about to hit this.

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

    Consequence: a custom header needs no mention in `include` and is already present. And if you
    were relying on `include` to limit what your code can see, it does not do that.

**It returns `{}` outside an HTTP context rather than raising.** Safe to call unconditionally — from
a stdio-transport run, a unit test, anywhere. `get_http_request()` behaves differently and raises
`RuntimeError`; `get_http_headers` swallows exactly that and returns an empty dict. Prefer the
headers helper unless you genuinely need the request object.

**Context propagates into worker threads.** FastMCP runs synchronous tools in a worker thread by
default, which reasonably raises the question of whether a `ContextVar`-backed lookup still resolves.
It does — this project verified it empirically, with sync tools calling `_token()` through the worker
thread. You do not need `async def` on every tool to read headers.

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

### Name the header in the error

```python
raise ValueError("Missing token. Send Authorization: Bearer <servicenow-oauth-token>.")
```

A missing or unforwarded credential is the single most common integration failure with this pattern,
and it is what a stripped header looks like from inside your code. "Unauthorized" costs the
integrator hours; naming the exact header and scheme turns it into a thirty-second fix. If you are
accepting two headers (see [above](#when-authorization-is-already-taken)), name both — the reader
immediately sees which one they should be sending and goes to check their allowlist.

### Never log headers

!!! danger "Sample code logs the whole header dict"
    You will find `print(dict(request.headers))` in more than one getting-started guide, and it is a
    reasonable thing to write when the only header is one the platform already validated. In a
    passthrough server that same line writes a **live downstream credential** to your log sink, where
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

To point this server at Jira, GitHub, Salesforce, Workday, or an internal service, four things
change:

1. **The base URL environment variable.** `SERVICENOW_INSTANCE_URL` becomes
   `JIRA_BASE_URL`, `GITHUB_API_URL`, whatever. Keep reading it from the environment — see
   [Decisions](decisions.md#-env-file-rather-than-dotenv-in-the-server).
2. **The auth header format in `_call()`.** Not every API uses `Bearer`. GitHub's REST API accepts
   `Authorization: token <pat>` as well as `Bearer` for fine-grained tokens; Jira Cloud with an API
   token wants HTTP Basic (`base64(email:token)`), not Bearer; Salesforce and Workday are Bearer;
   plenty of internal services use a bespoke `X-Api-Key`. Check the actual docs — this is a one-line
   change that produces a `401` if you guess wrong.
3. **The tool set.** Six incident tools become six issue tools, six record tools, whatever the
   domain is.
4. **The identifier validation regex.** `INC\d+|[0-9a-f]{32}` becomes `[A-Z][A-Z0-9]+-\d+` for a
   Jira key, an owner/repo pattern for GitHub, a 15-or-18-character alphanumeric for a Salesforce
   ID. Keep it strict, keep it an allowlist, keep it at the boundary.

What does **not** change:

- The two-layer model, and the discipline of debugging the layers separately.
- Header precedence, the moment an inbound layer appears: dedicated header first, `Authorization` as
  the fallback, inbound scheme explicitly rejected.
- Finding and configuring the header allowlist of whatever sits in front, before anything works.
- `stateless_http=True`.
- Reading the credential per request, never caching it.
- Never logging headers; header-only transport; validating anything that reaches a URL path.

That list is the pattern. The rest is one API's vocabulary.
