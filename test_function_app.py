"""Self-check: `uv run --group azure test_function_app.py`. No network, no Azure, no ServiceNow.

Drives real MCP requests through the same Azure Functions ASGI shim that runs in the cloud, so
the two things that could plausibly break there are caught here instead of in a deployment:

  1. Lifespan. FastMCP's session manager is started by Starlette's lifespan event. If the host
     never sends it, every request dies with "Task group is not initialized".
  2. Chunked bodies. The streamable-HTTP reply is SSE, sent as several ASGI body messages, and
     the shim cannot stream. It has to accumulate them -- a shim that kept only the first chunk
     would return a truncated, silently invalid response.
"""

import asyncio
import json
import os

os.environ.setdefault("SERVICENOW_INSTANCE_URL", "https://example.service-now.com/")

import azure.functions as func  # noqa: E402

import function_app  # noqa: E402

HEADERS = {
    "content-type": "application/json",
    # Streamable HTTP requires both: the server picks SSE, and rejects the request without it.
    "accept": "application/json, text/event-stream",
}


def request(method, params=None):
    body = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}
    return func.HttpRequest(
        method="POST",
        url="https://localhost/mcp",
        headers=HEADERS,
        params={},
        body=json.dumps(body).encode(),
    )


def rpc_result(response):
    """Pull the JSON-RPC result out of an SSE reply."""
    assert response.status_code == 200, (response.status_code, response.get_body()[:400])
    text = response.get_body().decode()
    data = [ln[len("data:"):].strip() for ln in text.splitlines() if ln.startswith("data:")]
    assert data, f"no SSE data frame in: {text[:400]!r}"
    payload = json.loads(data[0])
    assert "error" not in payload, payload["error"]
    return payload["result"]


async def drive():
    # One event loop for both: notify_startup parks the session manager's task group in a task on
    # the running loop, and a request on a different loop cannot reach it.
    middleware = function_app.app.middleware
    assert await middleware.notify_startup(), "ASGI lifespan startup failed"

    init = rpc_result(await middleware.handle_async(request("initialize", {
        "protocolVersion": "2025-06-18",
        "capabilities": {},
        "clientInfo": {"name": "self-check", "version": "0"},
    })))
    assert init["serverInfo"]["name"] == "servicenow-incidents", init

    tools = rpc_result(await middleware.handle_async(request("tools/list")))["tools"]

    # Shut the lifespan down inside this loop. Left running, the task is cancelled when the loop
    # closes, Starlette reports lifespan.shutdown.failed, and the check prints a CancelledError
    # traceback immediately before "ok" -- which reads exactly like a failure and is not one.
    await middleware.notify_shutdown()
    return init, {t["name"] for t in tools}


def test_asgi_shim_serves_mcp():
    _, names = asyncio.run(drive())
    assert names == {"list_incidents", "get_incident", "create_incident", "update_incident",
                     "add_comment", "resolve_incident"}, names


def test_anonymous_auth_level():
    # A function key would ride x-functions-key and so would not collide with the caller's
    # Authorization header -- but Foundry calls from inside Microsoft's network and cannot be
    # allow-listed, so the key would lock out the only intended client. Deliberate, not an oversight.
    assert function_app.app.auth_level == func.AuthLevel.ANONYMOUS


if __name__ == "__main__":
    test_asgi_shim_serves_mcp()
    test_anonymous_auth_level()
    print("ok")
