# Building an MCP server for AgentCore

How to write an MCP server that AgentCore Runtime will actually accept and that a model can
actually use. This page is about the server; [Deployment](deployment.md) is about shipping it, and
[Downstream auth](downstream-auth.md) is about the credential it carries onward.

The worked example is a ServiceNow incident server — six tools, two dependencies, one file. Nothing
below is ServiceNow-specific except the field names.

## The runtime contract

AgentCore does not negotiate. It starts your process, health-checks a fixed address, and routes
POSTs to a fixed path. Every requirement below has a failure mode that looks like something else.

| Requirement | Get it wrong and |
| --- | --- |
| Bind `0.0.0.0` | `127.0.0.1` binds inside the container's own loopback. The process is up, the logs are clean, and nothing outside the container can reach it. Reads as a health-check timeout. |
| Port **8000** for `--protocol MCP` | `8080` is the HTTP protocol port, `9000` is A2A. A server listening on the wrong one fails the health check with no MCP-level error, because no MCP request was ever made. |
| Path `/mcp`, POST only | Requests to any other path 404. `GET /mcp` is not a fallback — there is no SSE-upgrade endpoint to discover. |
| Streamable HTTP transport | The older HTTP+SSE two-endpoint transport does not fit the single-path contract. |
| Tolerate an injected `Mcp-Session-Id` | AgentCore generates the id and injects it. A server that tracks sessions will not recognise an id it never issued and will reject the request. `stateless_http=True` sidesteps this: every request stands alone and the header is ignored. |

One line satisfies all of it:

```python
mcp.run(transport="http", host="0.0.0.0", port=int(os.getenv("PORT", 8000)),
        path="/mcp", stateless_http=True)
```

`PORT` stays overridable so a local run can move off 8000 when MkDocs wants it — the default is the
contract.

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

    The one to know by name: **`-32005 RetryableConflictException`** also arrives as a 200. MCP
    clients do **not** auto-retry it — the retry is yours to write, or the call just fails.

A tool that raises becomes `"isError": true` in a 200 body. Same rule.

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

What never goes in: the credential itself. `_token()`'s error names the headers it looked at and
nothing it found.

Errors are also worth raising where the downstream *doesn't*. ServiceNow returns 200 when a state
model rule silently blocks a transition, so `resolve_incident` re-reads the state it just wrote and
raises if it did not take. A tool that reports success on a write that did not happen is worse than
one that fails.

## Dependencies and the deployment bundle

Runtime dependencies here: `fastmcp` and `httpx`. That is the whole list, and it should stay short —
every dependency is install time on every cold start and a version that can drift under you in a
managed runtime.

Client-only and tooling dependencies go in **non-default dependency groups**, so the export that
builds the bundle drops them:

```toml
dependencies = ["fastmcp>=3.4", "httpx>=0.27"]

[dependency-groups]
dev  = ["mcp-proxy-for-aws>=1.6.4"]   # SigV4 signing, client side only
docs = ["mkdocs-material>=9.5"]
```

```bash
uv export --format requirements-txt --no-hashes --no-dev --no-emit-project -o requirements.txt
```

`mcp-proxy-for-aws` pulls in `boto3`; `--no-dev` keeps all of it out of the deployed bundle. The
server never signs anything — AgentCore verifies SigV4 before the request reaches your process.
`docs` is non-default too, so `mkdocs-material` never ships either. Details of the export and
deploy steps are in [Deployment](deployment.md).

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
| Credential precedence | the custom header wins over `Authorization`; `Bearer ` is stripped case-insensitively; a missing token raises instead of calling downstream anonymously |
| Inbound-signature guard | an `AWS4-HMAC-SHA256` value in `Authorization` is never mistaken for a downstream token — on a deployed runtime that header always holds the AWS signature |
| Path-traversal rejection | `../sys_user`, `INC1/../sys_user`, `<32-hex>/../sys_user` and friends are refused *before* any lookup, asserted by a `_call` stub that fails if called |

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

## Next

- [Deployment](deployment.md) — configure, deploy, and tear down on AgentCore Runtime
- [Downstream auth](downstream-auth.md) — carrying the caller's credential to the downstream API
