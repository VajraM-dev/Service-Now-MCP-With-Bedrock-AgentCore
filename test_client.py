"""Smoke test for the ServiceNow MCP server on AgentCore Runtime (or localhost).

  AGENT_RUNTIME_ARN=arn:aws:bedrock-agentcore:... SERVICENOW_TOKEN=... uv run test_client.py
  MCP_URL=http://localhost:8000/mcp SERVICENOW_TOKEN=... uv run test_client.py
"""

import asyncio
import json
import os

from mcp import ClientSession
from mcp.client.streamable_http import streamablehttp_client
from mcp_proxy_for_aws.client import aws_iam_streamablehttp_client

REGION = os.environ.get("AWS_REGION", "us-east-1")
TOKEN = os.environ["SERVICENOW_TOKEN"]
MCP_URL = os.environ.get("MCP_URL")
# Deployed, Authorization carries the SigV4 signature, so the token needs AgentCore's
# custom-header prefix -- the only prefix the runtime is guaranteed to forward.
HEADERS = {"X-Amzn-Bedrock-AgentCore-Runtime-Custom-ServiceNow-Token": TOKEN}


def transport():
    if MCP_URL:
        return streamablehttp_client(MCP_URL, headers={"Authorization": f"Bearer {TOKEN}"},
                                     terminate_on_close=False, timeout=120)
    arn = os.environ["AGENT_RUNTIME_ARN"].replace(":", "%3A").replace("/", "%2F")
    return aws_iam_streamablehttp_client(
        endpoint=f"https://bedrock-agentcore.{REGION}.amazonaws.com/runtimes/{arn}/invocations?qualifier=DEFAULT",
        aws_region=REGION,
        aws_service="bedrock-agentcore",
        headers=HEADERS,
        terminate_on_close=False,  # every AWS AgentCore sample disables the close-time DELETE
        timeout=120,
    )


async def main():
    async with transport() as (read, write, _):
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
