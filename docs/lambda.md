# AWS Lambda

`deploy-lambda.sh` puts the unmodified `server.py` on AWS Lambda behind the
[Lambda Web Adapter](https://github.com/awslabs/aws-lambda-web-adapter). The adapter ships as a
Lambda layer, execs `run.sh`, and proxies each invocation to the uvicorn/FastMCP HTTP server on
`127.0.0.1:8080`. Nothing in the MCP code knows it is on Lambda — the transport is the same
streamable HTTP at `/mcp`, and clients talk to it exactly as they would to a local process.

```bash
SERVICENOW_INSTANCE_URL=https://dev12345.service-now.com ./deploy-lambda.sh
```

The script is re-runnable: it creates on the first pass and updates on every one after. Tearing
down is one command, with a dry run to see what it would touch first:

```bash
./teardown-lambda.sh --dry-run
./teardown-lambda.sh
```

Overridable: `FUNC_NAME` (default `servicenow-mcp`), `AWS_REGION` (default `us-east-1`),
`ROLE_NAME` (default `${FUNC_NAME}-role`), `LWA_LAYER`.

## What gets created

The function itself, an execution role `servicenow-mcp-role` with `AWSLambdaBasicExecutionRole`, a
function URL, two resource-policy statements, and — on first invoke — the log group
`/aws/lambda/servicenow-mcp`. `teardown-lambda.sh` removes all of them, is idempotent, and locally
has only `.lambda-build/` and `.lambda-build.zip` to clean up — the build writes nothing else into
the working tree.

Function config: runtime `python3.11`, 1024 MB, 60 s timeout, x86_64. Two settings do the actual
work:

| Setting | Why |
| --- | --- |
| Handler `run.sh` | not a Python entrypoint — the adapter execs this shell script |
| `AWS_LAMBDA_EXEC_WRAPPER=/opt/bootstrap` | turns the adapter on; without it the layer is inert |

`AWS_LWA_ASYNC_INIT=true` was deliberately dropped. The INIT phase is CPU-boosted and unbilled, so
moving the import out of it only relocates the ~3 s `fastmcp` import into the billed first
invocation; three controlled cold starts showed no difference either way, and 3 s has comfortable
headroom under the 10 s init cap.

## Packaging: a zip, not a container

Lambda is manylinux x86_64; the machine you build on may not be. `uv export` writes
`.lambda-build/requirements.txt` — inside the build directory, so the build leaves nothing behind
in the working tree — then:

```bash
uv pip install --python-platform x86_64-manylinux2014 --python-version 3.11 \
  --target .lambda-build -r .lambda-build/requirements.txt
```

cross-installs Linux wheels, so no Docker is needed to build a deployable package on Windows or
macOS. The result is 16.9 MB zipped and ~55 MB unzipped, against limits of 50 MB for a direct upload
and 250 MB unzipped — comfortable, but not by an order of magnitude. The packaging step asserts the
zip is under 50 MB before it uploads.

`bin/` is skipped when the zip is built. `--python-platform` cross-installs Linux *wheels*, but the
console-script launchers are still generated for the build host — on Windows that is 15 `.exe` files
Lambda will never run, and shipping them makes the artifact differ depending on who built it.

`SERVICENOW_INSTANCE_URL` has to be a bare https host: no path, no port, no query. The deploy
rejects anything else, because the value is interpolated into the AWS CLI's `--environment`
shorthand, which splits on `,` and `=` — a value carrying either would quietly become a different
set of environment variables.

The handler lives in the repo as `lambda-run.sh` and is copied into the package as `run.sh`, the
name the adapter execs. The rename is only to stop a Lambda-only file with a totally generic name
sitting next to `server.py`: running `./run.sh` locally would set `HOME=/tmp` and bind port 8080
instead of the documented 8000.

### Rejected: precompiled bytecode

`/var/task` is read-only, so CPython cannot cache `.pyc` and recompiles the whole import graph on
every cold container. `uv pip install --compile-bytecode` is the obvious lever, and in isolation it
is a real 2.5x on `import fastmcp` (~1.4 s → ~0.56 s locally).

It was rejected anyway. Shipping the bytecode takes the package from 17.2 MB to 30.6 MB zipped
(62 → 98 MB unzipped), and measured end to end the cold start got *slower*: 4.33/4.38/4.39 s
without it against 4.50/4.55/4.77 s with it, three trials each. The extra download and unzip more
than eat the faster import. Recorded so nobody re-derives it.

Both columns were measured before `bin/` was dropped from the zip, so both are about 0.4 s above
what the current package does — the comparison between them still holds.

## The layer version is pinned by hand

```
arn:aws:lambda:<region>:753240598075:layer:LambdaAdapterLayerX86:29
```

Version 29 is adapter 1.1.0, x86_64. Account `753240598075` is the same in every commercial region.
There is no API to discover the latest version — `ListLayerVersions` is denied on public layers —
so the version lives in the script and has to be bumped manually.

## The traps

Four things cost real time on the way to a working deployment. Each is handled in the scripts; they
are recorded here because the symptoms name nothing useful.

!!! warning "A public function URL needs *two* policy statements"
    Since October 2025, `AuthType: NONE` requires both `lambda:InvokeFunctionUrl` **and**
    `lambda:InvokeFunction`, the latter granted with `--invoked-via-function-url` — which sets the
    `lambda:InvokedViaFunctionUrl` condition, so the grant cannot be used through any other
    invocation path.

    With only `InvokeFunctionUrl`, every request — including a bare `GET /` — comes back as:

    ```
    403 {"Message":"Forbidden. For troubleshooting Function URL authorization issues, see: …"}
    x-amzn-ErrorType: AccessDeniedException
    ```

    Nothing in that message says what is missing. Note also that the API *rejects*
    `--function-url-auth-type` on the `InvokeFunction` statement. AWS CLI older than ~2.19 has no
    `--invoked-via-function-url` flag at all; the script detects that ("Unknown options") and falls
    back to `uvx --from 'awscli>=1.42' aws` for that one call.

!!! warning "Building the zip on Windows"
    Git Bash has no `zip`, and two things silently break a Windows-built package: `run.sh` loses
    its Unix executable bit (the adapter execs it → permission denied) and keeps CRLF line endings
    (`/bin/sh` → `cannot execute: required file not found`). Both surface as an unexplained cold
    start, minutes after the upload succeeded.

    The script builds the zip with Python's `zipfile`, which is the only portable way to set an
    entry's mode: it forces 0755 on `run.sh` and rewrites CRLF to LF on the way in. `.gitattributes`
    pins `*.sh` to LF as well, so the strip only matters for a working tree that predates it.

!!! warning "Invoke mode must stay BUFFERED"
    `response_stream` looks like the natural fit for `text/event-stream`, but it never terminates
    an empty body: `notifications/initialized` answers `202` with no content and the stream hangs
    open until the client gives up (measured: curl sat for 25 s and received 0 bytes). Buffering
    costs nothing here because `stateless_http=True` closes the SSE stream as soon as the single
    reply is written.

    The adapter's `AWS_LWA_INVOKE_MODE` and the function URL's `InvokeMode` must also *agree*, or
    responses arrive wrapped in the raw Lambda proxy envelope
    (`{"statusCode":…,"body":"…","isBase64Encoded":false}`) instead of the decoded body. Changes to
    the URL's invoke mode take a short while to propagate.

!!! warning "Git Bash mangles log group names"
    MSYS rewrites any argument starting with `/` into a Windows path, so
    `--log-group-name /aws/lambda/servicenow-mcp` became
    `C:/Program Files/Git/aws/lambda/…` and the delete failed validation — silently, leaving the log
    group behind after a "successful" teardown. Both scripts `export MSYS_NO_PATHCONV=1` at the
    top rather than patching the one call, so any future argument starting with `/` is covered
    too. Harmless on Linux and macOS.

## Auth posture

The function URL is `AuthType: NONE` — public. That is deliberate, and it is the same posture as
running the plain HTTP server anywhere else (see [Decisions](decisions.md)): the server stores no
credentials, so there is nothing on it to steal, and every request still has to carry a live
ServiceNow OAuth token or ServiceNow answers `401`.

`AWS_IAM` is not usable here. SigV4 wants the `Authorization` header, and that header already
carries the caller's ServiceNow token; adopting it would mean moving the token to a custom header
and changing `server.py` — exactly the coupling the `bedrock-agentcore` branch demonstrates.

The honest trade-off: the endpoint is open to the internet, reachable by anyone, and an
unauthenticated request still costs a Lambda invocation. If that matters, put CloudFront with
Origin Access Control in front of an `AWS_IAM` function URL and keep the signing at the edge.

## Smoke test

```bash
MCP_URL=https://<id>.lambda-url.us-east-1.on.aws/mcp SERVICENOW_TOKEN=$SERVICENOW_TOKEN uv run test_client.py
```

From a clean deploy: `initialize` → 200 (3.89 s, cold), `notifications/initialized` → 202 (0.82 s),
`tools/list` → 200 returning all six tools (0.80 s), `tools/call list_incidents` → 200 reaching the
real instance and correctly surfacing its `401` for a dummy token (1.11 s). Cold start ~3.9 s, warm
calls ~0.8 s.

Check your account's concurrency limit before assuming headroom — `aws lambda
get-account-settings` on the account used here reported `ConcurrentExecutions: 10`, a new-account
default well below the usual 1000.
