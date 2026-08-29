#!/usr/bin/env bash
# Remove every AWS resource deploy.sh created. Idempotent.
#   ./teardown.sh            # delete
#   ./teardown.sh --dry-run  # preview
set -euo pipefail
cd "$(dirname "$0")"

AGENT_NAME=${AGENT_NAME:-servicenow_incidents}
REGION=${AWS_REGION:-us-east-1}
export AGENTCORE_SUPPRESS_RECOMMENDATION=1
export PYTHONIOENCODING=utf-8

if [[ "${1:-}" == "--dry-run" ]]; then
  agentcore destroy --agent "$AGENT_NAME" --dry-run
  exit 0
fi

# Removes runtime + endpoint, CodeBuild project, IAM execution role, and the S3 code artifacts.
agentcore destroy --agent "$AGENT_NAME" --force || true

# destroy does not touch log groups.
aws logs describe-log-groups --region "$REGION" \
    --log-group-name-prefix "/aws/bedrock-agentcore/runtimes/${AGENT_NAME}" \
    --query 'logGroups[].logGroupName' --output text 2>/dev/null \
  | tr '\t' '\n' | grep . | while read -r lg; do
      echo "deleting log group $lg"
      aws logs delete-log-group --region "$REGION" --log-group-name "$lg" || true
    done || true   # grep exits 1 when there are no log groups; pipefail would abort the script

# Only requirements.txt is ours to delete. `.bedrock_agentcore.yaml` holds EVERY configured agent,
# and `agentcore destroy` already removes just this agent's entry -- deleting the file would strip
# the config for any sibling agent and leave its AWS resources orphaned with no way to destroy them.
rm -f requirements.txt
echo "Teardown complete."
