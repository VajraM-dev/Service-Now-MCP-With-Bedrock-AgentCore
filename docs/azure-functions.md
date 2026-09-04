# Azure Functions

`deploy-azure.sh` puts the unmodified `server.py` on Azure Functions (Flex Consumption). The
Functions host owns the process, so instead of a server that binds a port it wants an ASGI
application object — `function_app.py` hands it `mcp.http_app()` and changes nothing else. The
transport is the same streamable HTTP at `/mcp`, and clients talk to it exactly as they would to a
local process.

```bash
export AZURE_RESOURCE_GROUP=<an existing resource group>
SERVICENOW_INSTANCE_URL=https://dev12345.service-now.com ./deploy-azure.sh
```

The script is re-runnable: it creates on the first pass and updates on every one after. Tearing
down is one command, with a dry run to see what it would touch first:

```bash
./teardown-azure.sh --dry-run
./teardown-azure.sh
```

`AZURE_RESOURCE_GROUP` is required and has no default — the group must already exist, and a script
that creates resources should not guess where to put them. Optional: `AZURE_LOCATION` (default
`eastus2`), `AZURE_FUNCTIONAPP_NAME`, `AZURE_STORAGE_NAME`.

## Assume the resource group is shared

This is the constraint that shapes the whole script. It was written against a group that already
held live resources — search, an AI account and project, an API gateway, a bot service, a logging
workspace — none of them belonging to this project. A deployment that is casual about names, or a
teardown that reaches for `az group delete`, takes all of that with it.

Nothing here needs a dedicated group. It needs a deployment that can only ever remove what it
itself created, which is a useful property even when the group *is* yours.

So the deploy creates three resources and tags all of them `created-by=servicenow-mcp-deploy`:

| Resource | Name | Why it is ours and not borrowed |
| --- | --- | --- |
| Function app | `servicenow-mcp-<suffix>` | Flex Consumption, Python 3.13 |
| Storage account | `stsnowmcp<suffix>` | the Functions host writes its own containers, queues and host locks into whatever storage it is given; pointing it at the group's existing account mixes runtime state into someone else's data and makes teardown ambiguous |
| App Service plan | `ASP-<group>-xxxx` | not asked for — `az functionapp create` makes an implicit FC1 plan and leaves it untagged. See the trap below |

Application Insights is disabled. Attaching to an App Insights resource already in the group would
mix our telemetry into someone else's and could not be cleanly removed, and creating a second one is
another thing to tear down for logs we do not need.

The suffix is `sha256(subscription_id + "/" + resource_group)[:6]`. A function app name is a public
DNS label on `azurewebsites.net`, so a fixed one collides with every other tenant that had the same
idea; deriving it keeps the name unique, stable across re-runs, and identical in the teardown
script without either having to record state.

!!! warning "Both scripts refuse to touch a resource they did not create"
    Deploy checks the tag before it configures anything; teardown checks it before it deletes
    anything. A resource of the right name carrying the wrong tag — or none — is left alone with a
    loud `REFUSE`, because in a shared group that is the difference between a teardown and an
    incident:

    Pointing the teardown at a real, live, untagged storage account in the group produces this and
    nothing else:

    ```
    $ AZURE_STORAGE_NAME=<someone else's account> ./teardown-azure.sh --dry-run
    REFUSE storage account <someone else's account> -- created-by is '<none>',
           not 'servicenow-mcp-deploy'. Not ours; leaving it.
    ```

    There is deliberately no `az group delete` anywhere in `teardown-azure.sh`. Teardown ends by
    printing what is still in the group, so it is obvious that everything else survived.

## The traps

Four things cost real time here. Each is handled in the scripts, or recorded because the symptoms
name nothing useful.

!!! warning "Interrupting a zip deploy leaves the app Stopped"
    `az functionapp deployment source config-zip` stops the app for a Flex deployment and starts it
    again at the end. Kill it in between — Ctrl-C, a dropped session — and the restart never
    happens. Every request then answers a bare `403` with nothing in it about why, and
    `az functionapp show` reports `state: Stopped` while `enabled` is still `true`, which reads like
    the app is fine.

    `az functionapp start` brings it straight back. Re-run the deploy afterwards anyway: the package
    that was mid-upload is of unknown vintage, and the deploy is idempotent.

!!! warning "`az functionapp create` leaves a third resource behind, untagged"
    It creates an implicit `FC1` plan called `ASP-<group>-xxxx`. Nothing mentions it, and because
    it carries no tags the teardown's own guard *refuses* it — so a first cut of these scripts
    would have stranded an empty Flex plan in someone else's resource group permanently.

    The deploy now tags it, but only when it is unmistakably ours: Flex tier, hosting exactly the
    one app just created. A plan with other sites on it is reported and left alone. Teardown finds
    it by tag rather than by the app's `serverFarmId`, so a re-run still finds it once the app is
    already gone, and deletes it after the app — a plan with a site on it cannot be removed.

!!! warning "`defaultHostName` comes back empty"
    az CLI 2.81 returns Flex apps in the nested ARM shape, so `defaultHostName` sits under
    `properties` and a top-level `--query defaultHostName` yields `""` with no error. The deploy
    printed its endpoint as `https:///mcp` and looked broken while the app was serving perfectly.
    Both shapes are asked for now:

    ```
    --query "properties.defaultHostName || defaultHostName"
    ```

    `tags` is still top-level in that shape, which is why the tag guards were unaffected.

!!! warning "A zip push can answer GatewayTimeout"
    ```
    ERROR: Gateway Timeout({"error":{"code":"GatewayTimeout","message":"The gateway did not
    receive a response from 'Microsoft.Web' within the specified time period."}})
    ```

    This is the status poll giving up, not the deployment failing — the app kept serving the
    previous code throughout, and observed once in four deploys. `--timeout 600` gives it room.
    Since the deploy is idempotent, the response to one is to run it again.

## What makes it work

Three settings, and none of them are in `server.py`.

| Setting | Where | Why |
| --- | --- | --- |
| `routePrefix: ""` | `host.json` | Functions serves under `/api` by default. Clearing it puts the endpoint at `/mcp`, the same path as every other branch |
| `AsgiFunctionApp` | `function_app.py` | wraps the Starlette app; registers a catch-all `/{*route}` so the ASGI app does its own routing |
| `SERVICENOW_INSTANCE_URL` | app setting | `server.py` reads it at import. Missing, the worker cannot import `function_app` and every request answers 500 with nothing useful in the body |

### Lifespan is the thing that could have broken

FastMCP's streamable-HTTP session manager is started by Starlette's lifespan event. A host that
never sends one leaves it uninitialised, and every request fails with `Task group is not
initialized. Make sure to use run()` — a message that points at FastMCP and not at the host.

Azure's shim does send it. `AsgiFunctionApp` calls `notify_startup()` on the first request and
raises `RuntimeError("ASGI middleware startup failed.")` if the app does not complete startup, so
the failure mode is loud rather than silent. The lifespan task then lives on the worker's event
loop for as long as the instance does.

### Chunked bodies are accumulated, not truncated

The reply to an MCP call is `text/event-stream`, sent as several ASGI body messages. Azure's shim
cannot stream — it says so in a comment pointing at
[azure-functions-host#4926](https://github.com/Azure/azure-functions-host/issues/4926) — but it
appends every chunk and returns `b"".join(buffer)`, so the full SSE frame arrives in one buffered
response.

This is the same posture the Lambda deployment ends up in for a different reason, and it is safe
for the same one: `stateless_http=True` closes the stream as soon as the single reply is written,
so there is never a second frame to wait for.

Both properties are checked offline, before any deployment:

```bash
uv run --group azure test_function_app.py
```

It drives a real `initialize` and `tools/list` through `AsgiMiddleware` and asserts all six tools
come back — which is only possible if the lifespan ran and the SSE body survived intact.

## Python 3.13, not 3.11

The exported requirements pin `azure-functions` by interpreter: `1.25.0` below Python 3.13, `2.3.0`
at and above. Deploying 3.11 while developing on 3.13 would ship a different major version of the
shim than the self-check exercises, which is exactly the kind of gap that turns into an
unreproducible cloud-only failure. Matching the runtime to the local interpreter closes it, and
3.13 is supported to October 2029 against 3.11's October 2027.

## Packaging: a zip with four files

Nothing is installed locally. Flex Consumption does a remote build — `--build-remote true` — so pip
resolves and compiles the wheels on the Linux image that will run them, and no cross-platform wheel
juggling is needed on Windows.

```
function_app.py  host.json  server.py  requirements.txt
```

`requirements.txt` is generated by `uv export` into `.azure-build/`, not into the working tree. It
is gitignored, and a stale committed copy is how a deploy quietly ships the wrong dependency set.

The `azure` dependency group exists so `azure-functions` stays out of the main dependencies —
`uv run server.py` and the Dockerfile remain free of anything cloud-specific.

## Auth posture

The endpoint is anonymous and public. That is deliberate, and it is the same posture as running the
plain HTTP server anywhere else (see [Decisions](decisions.md)): the server stores no credentials,
so there is nothing on it to steal, and every request still has to carry a live ServiceNow OAuth
token or ServiceNow answers `401`.

Azure offers something AWS did not. A function key travels in `x-functions-key`, so unlike SigV4 it
does *not* collide with the ServiceNow token already occupying `Authorization` — `AuthLevel.FUNCTION`
would have cost nothing in the code. It was still rejected: Foundry calls the endpoint from inside
Microsoft's network, and every client would have to be taught the extra header.

!!! note "Restricting it to the resource group is not a thing that exists"
    A resource group is a management and billing boundary, not a network one; Azure has no control
    that means "only resources in this group may call this". The nearest real equivalent is a
    private endpoint with every caller VNet-integrated — and the group has no VNet, the Foundry
    account and APIM instance are both on public endpoints, and moving them onto one would mean
    reconfiguring live resources that are not ours.

    Inbound IP restrictions are available and touch nothing else, but Foundry's egress is shared
    Microsoft infrastructure with no address to allow-list, and the `AIGateway` APIM SKU exposes no
    outbound IP either. An allow-list would lock out the intended caller and nobody else.

The honest trade-off: the endpoint is open to the internet and an unauthenticated request still
costs an execution. For a deployment that exists to be torn down when the job is done, that is the
right trade; for a standing one, front it with the APIM instance already in the group and keep the
gating there.

## Smoke test

```bash
MCP_URL=https://<app>.azurewebsites.net/mcp SERVICENOW_TOKEN=$SERVICENOW_TOKEN uv run test_client.py
```

A tool call that comes back with `ServiceNow 401: User is not authenticated` means the token
reaching the server is missing or expired — the server itself is fine, and that response proves the
passthrough is working end to end.

From the deployment this page was written against: `initialize` → 200, `tools/list` → 200 returning
all six tools, `tools/call list_incidents` → 200 returning real incident records from the instance.
Warm `initialize` measured at 0.91 / 0.89 / 1.34 s and `tools/list` at 0.86 s, straight `curl`, no
client startup in the numbers.

Run the same call with a stale token and it comes back `ServiceNow 401: User is not authenticated`.
Both outcomes prove the passthrough: the server never holds a credential, so what the token can see
is exactly what the caller can see.

Latency is bimodal, and it is worth knowing which number you are looking at. Repeated identical
`tools/list` calls came back 0.95 / 5.39 / 5.11 s — Flex scales to zero and assigns some requests to
a fresh instance, so ~0.9 s is a warm hit and ~5 s is a cold one. There is no steady state to quote:
an idle endpoint pays roughly 5 s on the next call.

`az functionapp restart` is not a way to measure this — it came back at 0.95 s, warm.

Client-side numbers are much larger and mostly not the server: `test_client.py` takes ~11 s warm and
23.6 s on a first post-deploy run, where the same three calls by `curl` total under 3 s. The rest is
`uv run` starting locally.

The endpoint is `/mcp`, not `/api/mcp`. `GET /` returns 404, which is correct — the ASGI app only
mounts the one route.
