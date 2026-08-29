# ServiceNow setup

What you need at the end of this page: an OAuth application on your instance, a user with the
right roles, a `.env`, and a working bearer token. The MCP server itself needs none of the OAuth
details — only `SERVICENOW_INSTANCE_URL`. Everything else here exists so a developer can mint a
token to send it.

Written against a fresh Personal Developer Instance (PDI).

## 1. Create the OAuth application

**All** → *System OAuth* → *Application Registry* → **New**.

Current releases show a picker with several options. Choose:

```
[Deprecated UI] Create an OAuth API endpoint for external clients
```

"Deprecated" here means the *form*, not the grant. The newer **New Inbound Integration
Experience** wizard steers you toward `client_credentials` or JWT, and `client_credentials` has no
user context — an incident created through it is attributed to the application, not to a person.
This server forwards a *user's* token, so it needs a grant that carries a user.

Fill in:

| Field | Value |
| --- | --- |
| Name | `mcp-client` |
| Client ID | leave generated |
| Client Secret | leave blank to auto-generate |

Save, then reopen the record and copy the **Client Secret** — you will need it in `.env`.

## 2. Redirect URL

Set **Redirect URL** to exactly:

```
http://localhost:8765/callback
```

`login.py` binds `127.0.0.1:8765` and passes this string as `redirect_uri` in both the
authorization request and the token exchange. ServiceNow compares it literally — a trailing slash
or `127.0.0.1` instead of `localhost` fails the exchange.

## 3. Scope Restriction must be `Broadly scoped`

!!! danger "This one costs an afternoon"
    With the default **Securely scoped**, you get a perfectly valid token that fails every single
    Table API call:

    ```json
    403 {"error":{"message":"User Not Authorized",
                  "detail":"Access to unscoped api is not allowed"}}
    ```

    The Table API (`/api/now/table/...`) lives in the global, *unscoped* namespace. A securely
    scoped OAuth entity is not allowed to reach it. Nothing about the token, the user, or their
    roles is wrong — the application record is.

Set **Scope Restriction** to `Broadly scoped`, and leave the **Auth Scopes** related list
**empty**. A single row there flips the entity back into strict allow-list mode and you are back
to the same 403.

On Zurich the equivalent control is a checkbox, **Allow access only to APIs in selected scope** —
it must be unchecked.

!!! note "Field not on the form?"
    **Scope Restriction**, **Default Grant Type**, and **OAuth Application User** are hidden from
    the default form on several releases. Either right-click the form header →
    *Configure* → *Form Layout* and add them, or edit the record through `oauth_entity.list`.

## 4. User roles

The token inherits the roles of whoever logs in at the browser prompt — the OAuth application
grants nothing on its own. That user needs:

- **`itil`** — read/write on the `incident` table.
- **`snc_platform_rest_api_access`** — permission to use the REST API at all.

!!! warning "Missing `snc_platform_rest_api_access` looks like a role problem, but isn't"
    Without it every Table API call returns `403 ... Failed API level ACL Validation`, **including
    for `admin`**. It is an API-level ACL evaluated before table ACLs, so adding more table roles
    changes nothing.

Prefer a dedicated integration user over `admin`. The token carries exactly that user's
permissions, so a scoped user gives you a scoped blast radius — and makes the audit trail on each
incident say something meaningful.

`get_incident` also reads `sys_journal_field` for work notes and comments. That table is commonly
ACL-blocked for non-admin users; the server degrades gracefully and returns
`"journal": "unavailable: ..."` rather than failing the read.

## 5. `.env`

```bash
SERVICENOW_INSTANCE_URL=https://devXXXXXX.service-now.com
SN_CLIENT_ID=<client id>
SN_CLIENT_SECRET=<client secret>
```

!!! important "`SN_CLIENT_*` never reaches the server"
    `server.py` reads exactly one variable: `SERVICENOW_INSTANCE_URL`. The client ID and secret
    are used **only** by `login.py` and `get_token.sh`, both of which are local developer helpers.
    The deployed container holds no ServiceNow credentials of any kind.

`.env` is gitignored. Keep it that way.

## 6. Getting a token

Browser flow (recommended — your password never touches the machine):

```bash
eval "$(uv run --env-file .env login.py)"
```

This opens `/oauth_auth.do`, you authenticate and consent in the browser, and the resulting code
is exchanged for a token locally. It sets `SERVICENOW_TOKEN` in the current shell and prints the
lifetime to stderr.

Password-grant fallback:

```bash
eval "$(./get_token.sh)"
```

Prompts for username and password (or reads `SN_USERNAME` / `SN_PASSWORD` from `.env`), posts a
`grant_type=password` request, and exports the same variable. Read the next section before
reaching for it.

## 7. Verify the token

```bash
curl -s -o /dev/null -w '%{http_code}\n' \
  -H "Authorization: Bearer $SERVICENOW_TOKEN" \
  "$SERVICENOW_INSTANCE_URL/api/now/table/incident?sysparm_limit=1"
```

| Code | Meaning |
| --- | --- |
| `200` | Everything is right. Token, roles, and scope restriction all check out. |
| `401` | Token problem: expired, truncated on copy, or never minted. Re-run `login.py`. |
| `403` | Token is valid, permissions are not. `Access to unscoped api is not allowed` → step 3. `Failed API level ACL Validation` → missing `snc_platform_rest_api_access`, step 4. |

Drop `-o /dev/null -w` to see the 403 body — the `detail` field tells you which of the two it is.

## Why the password grant often fails on a modern PDI

`get_token.sh` frequently returns:

```json
{"error_description":"access_denied","error":"server_error"}
```

That message is deliberately generic and tells you nothing. Two independent causes:

- **MFA.** PDIs enforce multi-factor authentication as of Yokohama. The ROPC (password) grant is a
  single round trip with a username and a password — there is nowhere in the protocol to carry a
  second factor, so the flow cannot complete no matter how correct the credentials are.
- **Instance hardening.** Zurich adds the property
  `glide.oauth.inbound.ropc.grant_type.disabled` (default `false`). Set to `true` it kills the
  password grant instance-wide.

The browser `authorization_code` flow sidesteps both: MFA is handled by ServiceNow's own login
page, and the grant is not the one being disabled. Use `login.py`.

!!! tip "Finding the real error"
    The genuine reason never reaches the HTTP response. **All** → *System Logs* → *All*, filter
    **Message** *contains* `Exception on token flow`. For more detail, set the log source
    `com.snc.integration.oauth` to **Debug** and retry.
