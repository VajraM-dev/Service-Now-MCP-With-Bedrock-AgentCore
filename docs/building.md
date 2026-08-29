# Building an MCP server

How to write an MCP server that a model can actually use and that you can run anywhere a process
runs. This page is about the server; [Downstream auth](downstream-auth.md) is about the credential
it carries onward.

The worked example is a ServiceNow incident server — six tools, two dependencies, one file. Nothing
below is ServiceNow-specific except the field names.

## Serving over HTTP

One line puts the whole thing on the network:

```python
mcp.run(transport="http", host="0.0.0.0", port=int(os.getenv("PORT", 8000)),
        path="/mcp", stateless_http=True)
```

| Argument | What it does |
| --- | --- |
| `transport="http"` | Streamable HTTP — a single endpoint that takes POSTed JSON-RPC and may stream the reply. The older HTTP+SSE transport used two endpoints and is not what you want for anything new. |
| `host="0.0.0.0"` | Bind all interfaces. **In a container this is mandatory:** `127.0.0.1` binds the container's own loopback, so the process is up, the logs are clean, and nothing outside can reach it. Reads as a health-check timeout, not as a bind error. Locally, `127.0.0.1` is the better default — it keeps the port off your LAN. |
| `port=...` | 8000 by default, overridable so a local run can move off it when something else wants the port. |
| `path="/mcp"` | The conventional endpoint. Not a protocol requirement, but every client, gateway example, and doc assumes it; picking something else buys nothing and costs an explanation in every integration. |
| `stateless_http=True` | Every request stands alone. No session to establish, no session id to track. |

`stateless_http` earns its place three times over: no session affinity, so any replica can serve any
request and a plain round-robin load balancer works with no sticky sessions; no session state to
leak, which is a **correctness** requirement when the request carries a per-user credential (see
[Downstream auth](downstream-auth.md#making-it-stateless)); and no `initialize` handshake to perform
before a one-shot `tools/call`, which makes the curl in [Testing](#testing-without-the-network) a
single request.

### Content negotiation

Responses come back as either `application/json` or `text/event-stream`, chosen per request. A
client that advertises only one gets `-32011` / **HTTP 406** before any tool runs. Send both:

```
Accept: application/json, text/event-stream
```

This bites in curl and in hand-rolled clients far more often than in real MCP SDKs, which set it
for you.

### Error transport

!!! warning "Almost every error is an HTTP 200"
    JSON-RPC errors travel *inside* a 200 response body. Only **401**, **403**, and **406** are
    non-200. Monitoring that alerts on 5xx will see a perfectly healthy server while every call
    fails.

A tool that raises becomes `"isError": true` in a 200 body. Same rule. Read the body, not the status
line.

## Choosing the framework shape

Two libraries with almost the same import surface:

| | `fastmcp` (v3) | `mcp.server.fastmcp` (official SDK) |
| --- | --- | --- |
| Import | `from fastmcp import FastMCP` | `from mcp.server.fastmcp import FastMCP` |
| Config | `host`/`port`/`path`/`stateless_http` are **`run()` / `http_app()` kwargs** | constructor args |
| Extras | header access, ASGI app, middleware | leaner |

This project uses `fastmcp` v3.

!!! danger "Pin the major version"
    `fastmcp>=3.4`, developed against **3.4.7**. In v2 the same settings were constructor
    arguments; passing them to `run()` on v2 — or to the constructor on v3 — fails in ways that
    read as a transport bug rather than a signature mismatch. An unpinned `fastmcp` in a
    requirements file resolves to whatever shipped this morning.

If you need uvicorn workers, custom middleware, or to mount the server under an existing app, skip
`mcp.run()` and take the ASGI app instead:

```python
app = mcp.http_app(path="/mcp", stateless_http=True)   # uvicorn app --host 0.0.0.0 --port 8000
```

Same contract, you just own the server loop. Nothing here needs it.

## Designing tools for an LLM caller

The mechanics are the easy part. These are the judgement calls.

### Docstrings are the contract

The model reads the docstring and nothing else. Anything the caller must know — accepted formats,
value codes, what not to do — goes inline, not in a wiki:

```python
@mcp.tool
def list_incidents(query: str = "", limit: int = 20, offset: int = 0) -> list[dict]:
    """List/search incidents.

    query: ServiceNow encoded query, e.g. "active=true^state!=6^ORDERBYDESCsys_created_on"
           or "assigned_to.user_name=abel.tuter^priority<=2". Empty = all active.
    """
```

That embedded query syntax is the difference between a model that filters server-side and one that
pulls everything and filters in the context window. Same for enumerations — `create_incident`
spells out `"1"` High / `"2"` Medium / `"3"` Low, and says priority is derived so don't set it.

### Keep the surface small

Six focused tools beat twenty overlapping ones. Every extra tool is permanent context cost on every
call and one more chance to pick wrong. Here: list, get, create, update, comment, resolve. Resolve
is separate from update not for symmetry but because state + close code + notes must land in a
single write — the split encodes a real constraint.

### One consistent shape across tools

!!! danger "The bug this project actually shipped"
    Some tools returned raw codes (`state: "6"`), others returned display labels
    (`state: "Resolved"`), because the response params were written per tool. A model that reads
    from `get_incident` and writes through `update_incident` then round-trips a value that no
    longer means what it did — silent data corruption, no error anywhere.

The fix was one shared constant, used by every tool that returns a record:

```python
_OUT = {"sysparm_fields": FIELDS, "sysparm_display_value": "true",
        "sysparm_exclude_reference_link": "true"}
```

Generalised: **if two tools can round-trip a value, they must agree on its representation.** Put
that agreement in one place the type checker or the reader can see, not in each call site.

### Labels over codes

`"Resolved"` beats `"6"` when the consumer is a model. It needs no lookup table, it survives being
summarised, and it is legible in a transcript when you are debugging. Codes are for machines that
already have the schema.

### Constrain the response

Two clamps, both cheap:

- an explicit field list (`sysparm_fields`) instead of the full record — ServiceNow incidents carry
  well over a hundred columns, almost all empty or internal;
- `min(limit, 100)` so no caller, model or human, can ask for the whole table.

Dumping a full record into a context window is expensive and makes the model *worse*, not better —
the signal drowns.

### Flexible in, strict about it

`get_incident` takes either `INC0010023` or a 32-char `sys_id`, because a model will have whichever
one it happened to read. Flexible input, strictly validated — which is the next section.

## Input validation at the trust boundary

Tool arguments are attacker-influenceable. Not "a user might typo" — the model may be *steered* by
text it read out of the downstream system itself. An incident description is user-supplied content;
if the model reads it and then chooses a tool argument from it, that text just reached your
parameters. Treat every argument as untrusted input.

The concrete case here: a value that lands in a **URL path segment**.

```python
def _sys_id(ref: str) -> str:
    if re.fullmatch(r"[0-9a-fA-F]{32}", ref):
        return ref
    if not re.fullmatch(r"INC\d+", ref, re.I):
        raise ValueError(f"Expected an incident number (INC0010023) or 32-char sys_id, got {ref!r}")
```

Without the second `fullmatch`, `../sys_user` in that position walks out of the incident table into
the user table — HTTP clients normalise dot-segments in the path before the request goes out, so
`.../table/incident/../sys_user` is sent as `.../table/sys_user`. Full read/write access to a
different API resource, from a tool that claims to fetch one incident.

That one guard closed two more paths at the same time: the same value is interpolated into
`sysparm_query` in `_sys_id` and in `get_incident`'s journal lookup, where a `^` or `=` would have
injected extra query operators.

!!! tip "The rule"
    Validate anything that reaches **a URL path, a query operator, or a field name** — the three
    places where a string stops being data and becomes structure. `fullmatch` against a narrow
    pattern, reject on failure. Allowlist, never blocklist.

Note it validates *before* the lookup call, so a bad ref costs nothing downstream, and the offline
test asserts exactly that with a `_call` stub that raises if touched.

## Errors

Raise a plain exception in a tool and FastMCP turns it into an MCP error result: `"isError": true`,
inside an HTTP 200.

!!! warning "`mask_error_details` defaults to `False`"
    Exception text reaches the client verbatim, and the traceback goes to the logs. So decide
    deliberately what belongs in the message — the default is *disclose*.

This project's call, in `_call`:

```python
raise ValueError(f"ServiceNow {r.status_code}: {r.text[:500]}")
```

The downstream response body goes to the caller, truncated. Justified because the caller already
holds the credential that produced it — they are entitled to that instance's error text, and the
body is the only thing that distinguishes an ACL denial from a bad field name from an expired
token. Without it every failure is an opaque 403.

What never goes in: the credential itself. `_token()`'s error names the header it looked at and
nothing it found.

Errors are also worth raising where the downstream *doesn't*. ServiceNow returns 200 when a state
model rule silently blocks a transition, so `resolve_incident` re-reads the state it just wrote and
raises if it did not take. A tool that reports success on a write that did not happen is worse than
one that fails.

## Dependencies

Runtime dependencies here: `fastmcp` and `httpx`. That is the whole list, and it should stay short —
every dependency is install time on every cold start, attack surface you did not write, and a
version that can drift under you.

```toml
dependencies = ["fastmcp>=3.4", "httpx>=0.27"]

[dependency-groups]
docs = ["mkdocs-material>=9.5"]
```

`docs` is a **non-default dependency group**, so `uv sync` does not install it and it never reaches
the image. Anything client-side or tooling-only belongs in a group like that, never in
`dependencies`.

The portable unit is the `Dockerfile`:

```dockerfile
FROM ghcr.io/astral-sh/uv:python3.11-bookworm-slim
WORKDIR /app
COPY pyproject.toml uv.lock ./
RUN uv sync --frozen --no-dev --no-cache
COPY server.py ./
EXPOSE 8000
CMD ["uv", "run", "--no-dev", "server.py"]
```

Seven lines and no build script. Lockfile and manifest are copied before the source so the dependency
layer caches across code changes; `--frozen` fails the build rather than silently resolving something
new; the server binds `0.0.0.0:8000`, which is what `EXPOSE` advertises. `SERVICENOW_INSTANCE_URL` is
the only required environment variable — there are no credentials to inject, which is the point of
[passthrough](downstream-auth.md).

## Testing without the network

`test_server.py` is an assert-based `__main__` self-check. No pytest, no fixtures, no conftest:

```python
if __name__ == "__main__":
    test_token_extraction()
    test_sys_id_passthrough()
    test_instance_url_normalised()
    print("ok")
```

It monkeypatches the two seams that touch the outside world — `get_http_headers` for inbound
headers and `_call` for outbound HTTP — and covers three things:

| Check | What it pins |
| --- | --- |
| `test_token_extraction` | `Bearer ` is stripped case-insensitively, a bare token is accepted, and a missing header raises instead of calling downstream anonymously |
| `test_sys_id_passthrough` | a 32-hex sys_id is used directly with **no** lookup, an INC number resolves through one, an unknown number raises — and `../sys_user`, `INC1/../sys_user`, `<32-hex>/../sys_user` and friends are refused *before* any lookup, asserted by a `_call` stub that fails if called |
| `test_instance_url_normalised` | a trailing slash on `SERVICENOW_INSTANCE_URL` never produces a double-slashed Table API URL |

That shape is deliberate. For a server like this, the tool bodies are thin wrappers over an HTTP
call — testing them offline mostly tests your mocks. The **auth and validation paths** are where the
real logic lives, they are the ones that fail catastrophically and silently, and they need no live
instance, no credentials, and no network. Highest value per line, runnable on a plane. Everything
else is better covered live.

The complement is a live smoke test: a raw `tools/call` against a locally running server, no client
library in the way.

```bash
curl -i -X POST http://localhost:8000/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -H "Authorization: Bearer $SERVICENOW_TOKEN" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call",
       "params":{"name":"list_incidents","arguments":{"limit":1}}}'
```

Stateless means no `initialize` handshake first and no session id. The reply is an SSE frame even
for a one-shot call:

```
HTTP/1.1 200 OK
content-type: text/event-stream

event: message
data: {"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"[…]"}],"isError":false}}
```

`jq` on that body returns nothing — strip the `data: ` prefix. And read `isError`, not the status
line: the 200 describes the transport, not the tool.

`test_client.py` is the same smoke test through the real MCP SDK, and it points at `MCP_URL` — so the
identical script exercises localhost and a deployed URL.

## Deploying it

There is no special runtime here. It is an ordinary HTTP service: a container, ECS or Cloud Run or
Fly or a VM with systemd, or a serverless function with an HTTP adapter in front of it — anything
that can run a process and terminate TLS. The requirements are short.

- **Reachable over HTTPS.** The caller's downstream credential is in a header on every request;
  plaintext is not an option.
- **`/mcp` routed to the process**, POST allowed, and the request body not buffered to death by a
  proxy with a small default.
- **Whatever inbound protection you choose in front.** The server has none of its own by design —
  see [the two-layer model](downstream-auth.md#the-two-layer-model) for what that does and does not
  cover, and expect to move the ServiceNow token off `Authorization` if the layer you add wants it.

`stateless_http=True` means horizontal scaling needs nothing extra: no sticky sessions, no shared
store, no draining logic. Scale on CPU and forget about it.

!!! note "Two worked examples"
    [AWS Lambda](lambda.md) behind the Lambda Web Adapter, on this branch: a zip and a layer put the
    *unmodified* `server.py` on a public function URL, which is the cheapest demonstration that this
    really is just an HTTP process. Nothing in the MCP code knows it is on Lambda.

    The `bedrock-agentcore` branch is the opposite end — AWS Bedrock AgentCore Runtime with IAM
    SigV4 inbound auth, where the header collision above stops being hypothetical and the platform
    imposes its own contract. Useful as a concrete instance of "put something in front of it", not
    as a requirement.

## Next

- [Downstream auth](downstream-auth.md) — carrying the caller's credential to the downstream API
- [Getting started](getting-started.md) — run it locally
- [Troubleshooting](troubleshooting.md) — when it doesn't
