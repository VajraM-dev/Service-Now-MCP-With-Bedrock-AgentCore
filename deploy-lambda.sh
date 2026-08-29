#!/usr/bin/env bash
# Deploy the ServiceNow MCP server to AWS Lambda, fronted by the Lambda Web Adapter.
# The adapter runs server.py unmodified -- it proxies each invocation to the HTTP
# server on 127.0.0.1:8080, so nothing in the MCP code knows it is on Lambda.
#
#   SERVICENOW_INSTANCE_URL=https://devXXXXX.service-now.com ./deploy-lambda.sh
#
# Re-runnable: creates on the first pass, updates on every one after.
set -euo pipefail
cd "$(dirname "$0")"

# Git Bash rewrites any argument starting with "/" into a Windows path, which silently
# corrupts log group names, IAM paths and the like. No-op on Linux and macOS.
export MSYS_NO_PATHCONV=1

FUNC=${FUNC_NAME:-servicenow-mcp}
REGION=${AWS_REGION:-us-east-1}
ROLE=${ROLE_NAME:-${FUNC}-role}
RUNTIME=python3.11
# Public layer, same account in every commercial region. v29 == adapter 1.1.0, x86_64.
# There is no API to discover the latest: ListLayerVersions is denied on public layers.
LWA_LAYER=${LWA_LAYER:-arn:aws:lambda:${REGION}:753240598075:layer:LambdaAdapterLayerX86:29}
BUILD=.lambda-build
ZIP=.lambda-build.zip
: "${SERVICENOW_INSTANCE_URL:?set SERVICENOW_INSTANCE_URL, e.g. https://dev12345.service-now.com}"
# This lands in the CLI's --environment shorthand, which splits on "," and "=". A value carrying
# either would silently become the wrong environment variables, so require a bare https host.
[[ $SERVICENOW_INSTANCE_URL =~ ^https://[A-Za-z0-9.-]+/?$ ]] || {
  echo "SERVICENOW_INSTANCE_URL must be a bare https host, e.g. https://dev12345.service-now.com"
  exit 1
}

# --- package ---------------------------------------------------------------
# Lambda is manylinux x86_64; this machine may not be. uv cross-installs from wheels, so no
# Docker is needed to build a deployable package on Windows or macOS.
# Deliberately no --compile-bytecode: it does halve the import, but the resulting 30 MB package
# takes longer to fetch and unzip than it saves. Measured both ways, see docs/lambda.md.
rm -rf "$BUILD" "$ZIP"
mkdir -p "$BUILD"
uv export -q --format requirements-txt --no-hashes --no-dev --no-emit-project \
  -o "$BUILD/requirements.txt"
uv pip install --quiet --python-platform x86_64-manylinux2014 \
  --python-version "${RUNTIME#python}" --target "$BUILD" -r "$BUILD/requirements.txt"
cp server.py "$BUILD/"
cp lambda-run.sh "$BUILD/run.sh"   # the adapter execs the handler by name

# Git Bash has no `zip`, and a Windows-built package silently breaks two ways: run.sh loses its
# executable bit (the adapter execs it -> "permission denied") and keeps CRLF endings
# (/bin/sh -> "cannot execute: required file not found"). zipfile fixes both portably.
python - "$BUILD" "$ZIP" <<'PY'
import os, sys, zipfile

src, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for root, _, files in os.walk(src):
        for f in files:
            path = os.path.join(root, f)
            rel = os.path.relpath(path, src).replace("\\", "/")
            # Console-script launchers, built for the *host* platform (.exe on Windows). Lambda
            # never runs them, and shipping them makes the artifact differ per build machine.
            if rel.startswith("bin/"):
                continue
            data = open(path, "rb").read()
            info = zipfile.ZipInfo(rel)
            # writestr ignores the archive's compression when handed a ZipInfo and stores the
            # entry raw; without this line the package is several times larger.
            info.compress_type = zipfile.ZIP_DEFLATED
            if f == "run.sh":
                data = data.replace(b"\r\n", b"\n")
                info.external_attr = 0o755 << 16
            else:
                info.external_attr = 0o644 << 16
            z.writestr(info, data)

size = os.path.getsize(out)
assert size < 50_000_000, f"zip is {size/1e6:.0f} MB; direct upload caps at 50 MB, stage it in S3"
print(f"package: {size / 1e6:.1f} MB")
PY

# --- execution role --------------------------------------------------------
ROLE_ARN=$(aws iam get-role --role-name "$ROLE" --query Role.Arn --output text 2>/dev/null || true)
if [[ -z "$ROLE_ARN" ]]; then
  echo "creating role $ROLE"
  ROLE_ARN=$(aws iam create-role --role-name "$ROLE" --query Role.Arn --output text \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}')
  aws iam attach-role-policy --role-name "$ROLE" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole
  sleep 10   # IAM is eventually consistent; CreateFunction 400s if the role isn't visible yet
fi

# --- function --------------------------------------------------------------
# AWS_LAMBDA_EXEC_WRAPPER is the whole integration: it points at the adapter's bootstrap,
# shipped by the layer at /opt. Without it the layer sits there inert and Lambda tries to
# import run.sh as a Python module.
ENV_VARS="Variables={SERVICENOW_INSTANCE_URL=$SERVICENOW_INSTANCE_URL,AWS_LAMBDA_EXEC_WRAPPER=/opt/bootstrap}"
CFG=(--handler run.sh --runtime "$RUNTIME" --role "$ROLE_ARN" --timeout 60
     --memory-size 1024 --layers "$LWA_LAYER" --environment "$ENV_VARS")

if aws lambda get-function --region "$REGION" --function-name "$FUNC" >/dev/null 2>&1; then
  echo "updating $FUNC"
  aws lambda update-function-code --region "$REGION" --function-name "$FUNC" \
    --zip-file "fileb://$ZIP" >/dev/null
  # Lambda rejects a configuration update while a code update is still settling.
  aws lambda wait function-updated-v2 --region "$REGION" --function-name "$FUNC"
  aws lambda update-function-configuration --region "$REGION" --function-name "$FUNC" \
    "${CFG[@]}" >/dev/null
else
  echo "creating $FUNC"
  aws lambda create-function --region "$REGION" --function-name "$FUNC" \
    --zip-file "fileb://$ZIP" --architectures x86_64 "${CFG[@]}" >/dev/null
fi
aws lambda wait function-active-v2 --region "$REGION" --function-name "$FUNC"
aws lambda wait function-updated-v2 --region "$REGION" --function-name "$FUNC"

# --- public function URL ---------------------------------------------------
# auth-type NONE: the server holds no credentials of its own, so there is nothing to steal --
# every request still needs a live ServiceNow OAuth token or ServiceNow answers 401.
# AWS_IAM is not an option here: SigV4 wants the Authorization header, and that header is
# already carrying the caller's ServiceNow token.
#
# BUFFERED, not response_stream. response_stream looks like the natural fit for
# text/event-stream, but it never terminates an empty body: `notifications/initialized`
# answers 202 with no content and the stream hangs open until the client gives up. Buffering
# costs nothing here -- stateless_http closes the SSE stream as soon as the reply is written.
# The adapter's own invoke mode must match this one, so both are left at the default.
URLCFG=(--auth-type NONE --invoke-mode BUFFERED)
if ! urlout=$(aws lambda create-function-url-config --region "$REGION" --function-name "$FUNC" \
                "${URLCFG[@]}" 2>&1); then
  # Only "it already exists" is expected here. Falling through on any other error would report
  # the update's ResourceNotFoundException and point at the wrong problem.
  grep -q ResourceConflictException <<<"$urlout" || { echo "$urlout"; exit 1; }
  aws lambda update-function-url-config --region "$REGION" --function-name "$FUNC" \
    "${URLCFG[@]}" >/dev/null    # converge an existing URL whose auth or invoke mode drifted
fi
URL=$(aws lambda get-function-url-config --region "$REGION" --function-name "$FUNC" \
        --query FunctionUrl --output text)

# NONE only removes IAM signing; the resource policy still has to grant the invoke, and since
# October 2025 that takes TWO statements -- InvokeFunctionUrl alone yields a bare 403 with no
# hint that anything is missing. --invoked-via-function-url pins the InvokeFunction grant to
# function-URL traffic; without it, `*` could invoke through every other path too.
# (The API rejects --function-url-auth-type on the InvokeFunction statement.)
grant() {  # $1 = statement id, rest = the action and its scoping flag
  local out
  out=$(aws lambda add-permission --region "$REGION" --function-name "$FUNC" \
          --statement-id "$1" --principal '*' "${@:2}" 2>&1) && return 0
  # add-permission is not idempotent, but the statement is byte-identical every run, so one that
  # already exists is already correct. Deleting it first would leave a window where a failed
  # re-add strands a working deployment behind the undiagnosable 403.
  grep -q ResourceConflictException <<<"$out" && return 0
  # CLIs older than ~2.19 have no --invoked-via-function-url flag. uv is already required by
  # this script, so borrow a current CLI rather than demanding a system upgrade.
  grep -q "Unknown options" <<<"$out" || { echo "$out"; exit 1; }
  out=$(uvx --from 'awscli>=1.42' aws lambda add-permission --region "$REGION" \
          --function-name "$FUNC" --statement-id "$1" --principal '*' "${@:2}" 2>&1) \
    || grep -q ResourceConflictException <<<"$out" || { echo "$out"; exit 1; }
}
grant FunctionURLAllowPublicAccess --action lambda:InvokeFunctionUrl --function-url-auth-type NONE
grant FunctionURLAllowPublicInvoke --action lambda:InvokeFunction --invoked-via-function-url

echo
echo "Deployed. MCP endpoint:"
echo "  ${URL%/}/mcp"
echo
echo "Test it:"
echo "  MCP_URL=${URL%/}/mcp SERVICENOW_TOKEN=\$SERVICENOW_TOKEN uv run test_client.py"
