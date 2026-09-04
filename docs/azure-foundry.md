# Azure AI Foundry

Foundry's **Add Model Context Protocol tool** dialog has an **OAuth Identity Passthrough** mode, and
that mode is this server's design written back as a checkbox. Foundry runs the OAuth
authorization-code flow against the identity provider you name, keeps the resulting token, and sends
it on each MCP request. The server reads it out of `Authorization` and forwards it to ServiceNow
unchanged. Nothing is stored anywhere in between, and every call runs under the ACLs of whoever
signed in — see [Downstream credential passthrough](downstream-auth.md).

The provider here is ServiceNow itself, not Entra ID. It is the same flow `login.py` performs
locally: the user gets the ServiceNow login page, authenticates, consents, and Foundry exchanges the
code for a token.

## Field values

For an instance `https://dev12345.service-now.com` and an endpoint from
[`deploy-azure.sh`](azure-functions.md):

| Field | Value |
| --- | --- |
| Name | anything unique, e.g. `servicenow-incidents` |
| Remote MCP Server endpoint | `https://<app>.azurewebsites.net/mcp` — the deploy prints it |
| Authentication | `OAuth Identity Passthrough` |
| Client ID | the `mcp-client` record's client ID (`SN_CLIENT_ID` in `.env`) |
| Client secret | the same record's secret (`SN_CLIENT_SECRET`) |
| Auth URL | `https://dev12345.service-now.com/oauth_auth.do` |
| Token URL | `https://dev12345.service-now.com/oauth_token.do` |
| Refresh URL | `https://dev12345.service-now.com/oauth_token.do` |

Auth and Token are the same two endpoints [`login.py`](authentication.md) uses, so if browser login
works locally these values are already proven. Refresh is not a third endpoint — ServiceNow refreshes
at the token endpoint with `grant_type=refresh_token`, so it takes the same URL as Token.

Leave **Scopes** at its default. `offline_access` is an OIDC convention that ServiceNow's
Application Registry does not use; a ServiceNow OAuth app issues a refresh token on the
authorization-code grant regardless. If consent fails with a scope error, clear the field.

!!! warning "Register Foundry's redirect URL before you connect"
    The `mcp-client` OAuth record currently carries `http://localhost:8765/callback`, which is
    `login.py`'s loopback listener. Foundry redirects to its own callback, and ServiceNow rejects any
    `redirect_uri` that is not on the record — the flow dies at the consent screen with
    `redirect_uri_mismatch`, which reads like a credentials problem and is not.

    Take the redirect URL Foundry shows you and add it to **System OAuth → Application Registry →
    mcp-client → Redirect URL**. The field holds multiple values, one per line, so the local one can
    stay for `login.py`. See [Instance setup](servicenow-setup.md).

## Why the endpoint has to be public

Foundry calls the MCP server from Microsoft's side of the network, so the endpoint must be reachable
public HTTPS. The function app is exactly that — `AuthLevel.ANONYMOUS`, deliberately, because the
bearer token is the only thing that was ever gating access. It is also why a function key was
rejected even though `x-functions-key` would not have collided with the token: Foundry's egress has
no address to allow-list, so every gate here locks out the intended caller rather than an attacker.
The reasoning and the trade-off are in [Auth posture](azure-functions.md#auth-posture).

This is also why Foundry's other authentication modes do not fit. Anything that puts its own
credential in the `Authorization` header displaces the ServiceNow token, which is the same header
collision that pushed the `bedrock-agentcore` branch into moving the token to a custom header and
patching `server.py` to read it. Passthrough avoids all of it.

## Checking it end to end

Before wiring Foundry up, confirm the deployed endpoint answers with a real token:

```bash
MCP_URL=https://<app>.azurewebsites.net/mcp SERVICENOW_TOKEN=$SERVICENOW_TOKEN \
  uv run test_client.py
```

If that lists the six tools and returns incidents, anything left is Foundry-side configuration —
almost always the redirect URL above. A tool call that comes back with
`ServiceNow 401: User is not authenticated` means the token reaching the server is missing or
expired, not that the server is misconfigured.
