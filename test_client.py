"""Smoke test for the ServiceNow MCP server.

    SERVICENOW_TOKEN=... uv run test_client.py
    MCP_URL=https://mcp.example.com/mcp SERVICENOW_TOKEN=... uv run test_client.py
"""

import asyncio
import json
import os

from mcp import ClientSession
from mcp.client.streamable_http import streamablehttp_client

URL = os.environ.get("MCP_URL", "http://localhost:8000/mcp")
TOKEN = os.environ["SERVICENOW_TOKEN"]


async def main():
    async with streamablehttp_client(
        URL, headers={"Authorization": f"Bearer {TOKEN}"}, timeout=120,
    ) as (read, write, _):
        async with ClientSession(read, write) as s:
            await s.initialize()
            print("tools:", [t.name for t in (await s.list_tools()).tools])
            r = await s.call_tool("list_incidents", {"limit": 3})
            for c in r.content:
                # tool returns JSON text; fall back to raw for error strings
                try:
                    print(json.dumps(json.loads(c.text), indent=2))
                except (ValueError, AttributeError):
                    print(c)


asyncio.run(main())
