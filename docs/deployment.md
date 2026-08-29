# Deployment

Target: **AWS Bedrock AgentCore Runtime**, `--protocol MCP`, `--deployment-type direct_code_deploy`,
IAM SigV4 inbound auth, `us-east-1`.

`direct_code_deploy` uploads the source and a requirements file and AWS installs them into a managed
Python runtime. No Dockerfile, no ECR repository, no ARM64 cross-build, no `cdk bootstrap`.

## The MCP runtime contract

AgentCore does not adapt to your server; the server has to match its contract exactly:

| Requirement | Value |
| --- | --- |
| Bind address | `0.0.0.0` |
| Port | `8000` |
| Path | `/mcp` |
| Method | `POST` only |
| Transport | streamable-HTTP |
| Session handling | stateless |

One line in `server.py` satisfies all of it:

```python
mcp.run(transport="http", host="0.0.0.0", port=int(os.getenv("PORT", 8000)),
        path="/mcp", stateless_http=True)
```

!!! warning "Two things that quietly break a compliant-looking server"
    - AgentCore injects an **`Mcp-Session-Id`** header on every request. The server must tolerate
      it. `stateless_http=True` means each request is handled independently and the id is ignored;
      a session-tracking server would reject the ids it never issued.
    - Responses may come back as **`application/json` or `text/event-stream`**. Clients must accept
      both — that is why `test_client.py` and the curl example in
      [Getting started](getting-started.md) send
      `Accept: application/json, text/event-stream`.

## Prerequisite

```bash
uv tool install bedrock-agentcore-starter-toolkit
```

!!! note "Ignore the deprecation banner"
    The toolkit prints a banner recommending the npm `@aws/agentcore` CLI. Both scripts export
    `AGENTCORE_SUPPRESS_RECOMMENDATION=1` to silence it. The Python toolkit still works, and it
    needs no Node, no npm, and no `cdk bootstrap`.

Both scripts also export `PYTHONIOENCODING=utf-8`. The CLI prints emoji in its help and progress
output, and a cp1252 console under Git Bash raises `UnicodeEncodeError` mid-render — you get a
Rich traceback instead of the command's output.

## Running it

```bash
SERVICENOW_INSTANCE_URL=https://devXXXXXX.service-now.com ./deploy.sh
```

Step by step, `deploy.sh`:

1. **Defaults and guards.** `AGENT_NAME` defaults to `servicenow_incidents`, `AWS_REGION` to
   `us-east-1`, and `SERVICENOW_INSTANCE_URL` is required — the script aborts if it is unset.
2. **Installs the zip shim** if `zip` is not on `PATH` (see below).
3. **Exports the dependency set** — `direct_code_deploy` installs from a requirements file, not
   from `pyproject.toml`:

    ```bash
    uv export --format requirements-txt --no-hashes --no-dev --no-emit-project -o requirements.txt
    ```

4. **Configures the agent:**

    ```bash
    agentcore configure \
      --entrypoint server.py \
      --name "$AGENT_NAME" \
      --protocol MCP \
      --deployment-type direct_code_deploy \
      --runtime PYTHON_3_11 \
      --requirements-file requirements.txt \
      --request-header-allowlist "X-Amzn-Bedrock-AgentCore-Runtime-Custom-ServiceNow-Token" \
      --disable-memory \
      --region "$REGION" \
      --non-interactive
    ```

    | Flag | Effect |
    | --- | --- |
    | `--entrypoint server.py` | the file AgentCore runs; its `__main__` block must start the server |
    | `--protocol MCP` | selects the MCP contract above rather than the plain HTTP invoke shape |
    | `--deployment-type direct_code_deploy` | source upload instead of a container build |
    | `--runtime PYTHON_3_11` | managed interpreter version |
    | `--requirements-file requirements.txt` | what AWS installs into that runtime |
    | `--request-header-allowlist …` | the only inbound header forwarded to the server besides the standard ones |
    | `--disable-memory` | no AgentCore Memory resource; this server is stateless and stores nothing |
    | `--region` / `--non-interactive` | region, and no prompts |

    Output lands in `.bedrock_agentcore.yaml`.

5. **Deploys**, passing the instance URL as a real environment variable:

    ```bash
    agentcore deploy --agent "$AGENT_NAME" --env SERVICENOW_INSTANCE_URL="$SERVICENOW_INSTANCE_URL"
    ```

6. **Prints status** with `agentcore status --agent "$AGENT_NAME"` — the agent ARN you need next.

## The zip shim

!!! danger "`❌ Error: Direct Code Deploy deployment unavailable (zip utility not found)`"
    On Git Bash for Windows, `agentcore configure` refuses `direct_code_deploy` outright with this
    error, and `agentcore deploy` raises the same thing later.

The check is a prerequisite gate, and only a gate:

- `cli/runtime/_configure_impl.py:434` — `if not shutil.which("zip"): return False, "zip utility not found"`
- `operations/runtime/launch.py:1260` — the same check, raised as a `RuntimeError`

All actual packaging happens in `utils/runtime/package.py` through Python's own `zipfile` module.
The `zip` binary is **never invoked**. The gate is testing for a tool the toolkit does not use, and
Git Bash ships no `zip`.

So `deploy.sh` satisfies the check and moves on:

```bash
mkdir -p .agentcore-bin
printf '@echo off\r\npython -m zipfile %%*\r\n' > .agentcore-bin/zip.bat
printf '#!/usr/bin/env sh\nexec python -m zipfile "$@"\n' > .agentcore-bin/zip
chmod +x .agentcore-bin/zip
PATH="$PWD/.agentcore-bin:$PATH"
```

!!! important "It must be `zip.bat`"
    `shutil.which` on Windows resolves candidates through `PATHEXT`. An extensionless shell script
    is invisible to it no matter how executable Git Bash thinks it is — only the `.bat` satisfies
    the gate. The extensionless copy exists so that anything in the shell that genuinely shells out
    to `zip` still works; it is not what unblocks the toolkit.

Both delegate to `python -m zipfile`, so the shim is functional rather than a stub, but nothing in
the deploy path ever calls it.

## Why `--no-dev` on the export

`mcp-proxy-for-aws` is in the `dev` group for a reason: it is a **client-side** dependency that
performs SigV4 signing for `test_client.py`, and it pulls in `boto3`. Dropping it from the export
keeps `boto3` and its transitive weight out of the deployed bundle, which needs only `fastmcp` and
`httpx`. The runtime never signs anything — AgentCore verifies SigV4 before the request reaches it.

## Header allowlist

```
--request-header-allowlist "X-Amzn-Bedrock-AgentCore-Runtime-Custom-ServiceNow-Token"
```

!!! warning "Do not use a plain custom header name"
    A name like `X-ServiceNow-Token` is not safe to rely on. The toolkit performs **no client-side
    validation** of allowlist entries — it passes the string straight through to `CreateAgentRuntime`,
    and the service decides. A name outside the accepted set fails at create time, or the header is
    simply not forwarded at runtime and the server sees no token. The
    `X-Amzn-Bedrock-AgentCore-Runtime-Custom-*` prefix is always permitted, so that is the one to use.

Why the token needs a custom header at all — the `Authorization` header is occupied by the SigV4
signature on a deployed runtime — is covered in [Authentication](authentication.md).

## Invoking the deployed runtime

The endpoint is derived from the agent ARN, URL-encoded into the path:

```
https://bedrock-agentcore.{region}.amazonaws.com/runtimes/{arn}/invocations?qualifier=DEFAULT
```

with `:` → `%3A` and `/` → `%2F` in the ARN. Requests must be **SigV4-signed with service
`bedrock-agentcore`**. `mcp-proxy-for-aws`'s `aws_iam_streamablehttp_client` does the signing;
`test_client.py` builds exactly that URL and calls it.

```bash
AGENT_RUNTIME_ARN=arn:aws:bedrock-agentcore:us-east-1:<account>:runtime/servicenow_incidents-XXXXXXXX \
SERVICENOW_TOKEN=<servicenow oauth token> \
uv run test_client.py
```

!!! note "Always pass `terminate_on_close=False`"
    A normal MCP client close sends `DELETE` to the session endpoint. Every AWS AgentCore sample
    disables it, and both transports in `test_client.py` follow suit. AWS does not document the
    reason, so treat "AgentCore rejects the DELETE" as inference rather than fact — but follow the
    convention, since any failure would surface at teardown of an otherwise successful run.

## Teardown

```bash
./teardown.sh --dry-run   # preview
./teardown.sh             # delete
```

The dry run enumerates exactly what goes:

```
✓ AgentCore agent: arn:aws:bedrock-agentcore:us-east-1:<account>:runtime/servicenow_incidents-XXXXXXXX
✓ S3 artifact: s3://bedrock-agentcore-codebuild-sources-<account>-us-east-1/servicenow_incidents/deployment.zip
✓ S3 artifact: s3://bedrock-agentcore-codebuild-sources-<account>-us-east-1/servicenow_incidents/source.zip
✓ IAM execution role: AmazonBedrockAgentCoreSDKRuntime-us-east-1-XXXXXXXXXX
```

Then `teardown.sh` runs `agentcore destroy --agent "$AGENT_NAME" --force`, deletes the log groups,
and removes the generated `requirements.txt` and `.bedrock_agentcore.yaml`.

Three things worth knowing:

- **CodeBuild cleanup is skipped.** `destroy` handles a CodeBuild project and its IAM role, but
  `direct_code_deploy` never creates either — the `codebuild` block in `.bedrock_agentcore.yaml`
  stays `null`, and those steps no-op.
- **`agentcore destroy` does not delete CloudWatch log groups.** `teardown.sh` deletes
  `/aws/bedrock-agentcore/runtimes/{agent}*` itself with the AWS CLI, tolerating the empty case
  (`grep` exits 1 with no matches, which `pipefail` would otherwise turn into an aborted script).

!!! danger "`destroy` deletes the IAM execution role"
    It skips the role only when **another agent in the same local `.bedrock_agentcore.yaml`**
    references it. That check is local and file-scoped: a role shared with an agent configured on a
    different machine, or in a different working directory, looks unreferenced and goes with the
    teardown. Only relevant if you pointed `--execution-role` at a pre-existing role.

## Naming constraint

AgentCore runtime names must match:

```
[a-zA-Z][a-zA-Z0-9_]{0,47}
```

Letters, digits, and underscores — **hyphens are not allowed**, and the name must start with a
letter. Hence `servicenow_incidents`, not `servicenow-incidents`.

## Overrides

| Variable | Default | Applies to |
| --- | --- | --- |
| `AGENT_NAME` | `servicenow_incidents` | `deploy.sh`, `teardown.sh` |
| `AWS_REGION` | `us-east-1` | `deploy.sh`, `teardown.sh` |

Set the same values for both, or teardown will look for an agent deploy never created.
