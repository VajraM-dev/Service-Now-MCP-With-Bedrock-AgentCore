#!/usr/bin/env bash
# Deploy the ServiceNow MCP server to Bedrock AgentCore Runtime.
#   SERVICENOW_INSTANCE_URL=https://devXXXXX.service-now.com ./deploy.sh
set -euo pipefail
cd "$(dirname "$0")"

AGENT_NAME=${AGENT_NAME:-servicenow_incidents}   # AgentCore names: letters/digits/_ only, no hyphens
REGION=${AWS_REGION:-us-east-1}
: "${SERVICENOW_INSTANCE_URL:?set SERVICENOW_INSTANCE_URL, e.g. https://dev12345.service-now.com}"
export AGENTCORE_SUPPRESS_RECOMMENDATION=1
export PYTHONIOENCODING=utf-8   # the CLI prints emoji; cp1252 consoles crash without this

# The toolkit gates direct_code_deploy on `shutil.which("zip")` but packages everything with
# Python's zipfile module -- it never runs the binary. Git Bash has no zip, so satisfy the check.
if ! command -v zip >/dev/null; then
  mkdir -p .agentcore-bin
  # .bat, not an extensionless script: shutil.which on Windows resolves via PATHEXT.
  printf '@echo off\r\npython -m zipfile %%*\r\n' > .agentcore-bin/zip.bat
  printf '#!/usr/bin/env sh\nexec python -m zipfile "$@"\n' > .agentcore-bin/zip
  chmod +x .agentcore-bin/zip
  PATH="$PWD/.agentcore-bin:$PATH"
fi

# direct_code_deploy installs from a requirements file, not pyproject.
uv export --format requirements-txt --no-hashes --no-dev --no-emit-project -o requirements.txt

# Two inbound auth modes. Default is IAM SigV4: callers sign with AWS credentials, so the
# ServiceNow token needs its own header. Set JWT_DISCOVERY_URL to instead have AgentCore validate
# the ServiceNow JWT itself -- then one Authorization header serves both layers, and any HTTP
# client works without signing. See docs/inbound-auth.md.
AUTH_ARGS=()
if [[ -n "${JWT_DISCOVERY_URL:-}" ]]; then
  : "${JWT_AUDIENCE:?set JWT_AUDIENCE to the ServiceNow OAuth Client ID, i.e. the aud claim}"
  AUTH_ARGS=(
    --authorizer-config "{\"customJWTAuthorizer\":{\"discoveryUrl\":\"$JWT_DISCOVERY_URL\",\"allowedAudience\":[\"$JWT_AUDIENCE\"]}}"
    --request-header-allowlist "Authorization"
  )
  echo "Inbound auth: JWT (issuer discovery at $JWT_DISCOVERY_URL)"
else
  AUTH_ARGS=(--request-header-allowlist "X-Amzn-Bedrock-AgentCore-Runtime-Custom-ServiceNow-Token")
  echo "Inbound auth: IAM SigV4"
fi

agentcore configure \
  --entrypoint server.py \
  --name "$AGENT_NAME" \
  --protocol MCP \
  --deployment-type direct_code_deploy \
  --runtime PYTHON_3_11 \
  --requirements-file requirements.txt \
  "${AUTH_ARGS[@]}" \
  --disable-memory \
  --region "$REGION" \
  --non-interactive

agentcore deploy --agent "$AGENT_NAME" --env SERVICENOW_INSTANCE_URL="$SERVICENOW_INSTANCE_URL"
agentcore status --agent "$AGENT_NAME"

echo
echo "Done. Export the ARN above as AGENT_RUNTIME_ARN, then: uv run test_client.py"
