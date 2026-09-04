"""Azure Functions entrypoint. The Functions host owns the process, so it wants an ASGI app
object, not a server that binds a port -- server.py's __main__ block never runs here. Nothing
else about the MCP server changes: same tools, same /mcp transport, same token passthrough."""

import azure.functions as func

from server import mcp

# ANONYMOUS, deliberately. The server holds no credentials of its own, so there is nothing on it
# to steal -- every request still has to carry a live ServiceNow OAuth token or ServiceNow answers
# 401. A function key would not collide with the caller's Authorization header (it rides
# x-functions-key), but Foundry calls from inside Microsoft's network with no address you can
# pin down, so a key locks out the intended client and nobody else. See docs/azure-functions.md.
#
# stateless_http closes the SSE stream as soon as the single reply is written, which is what makes
# this safe on a host that cannot stream: the ASGI shim buffers every chunk and returns them joined.
app = func.AsgiFunctionApp(
    app=mcp.http_app(path="/mcp", stateless_http=True),
    http_auth_level=func.AuthLevel.ANONYMOUS,
)
