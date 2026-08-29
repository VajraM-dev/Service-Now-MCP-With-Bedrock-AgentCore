#!/usr/bin/env bash
# Remove every AWS resource deploy-lambda.sh created. Idempotent.
#   ./teardown-lambda.sh            # delete
#   ./teardown-lambda.sh --dry-run  # list what would go
set -euo pipefail
cd "$(dirname "$0")"

# Git Bash rewrites any argument starting with "/" into a Windows path -- that turned
# --log-group-name into C:/Program Files/Git/aws/... and failed validation, silently leaving
# the log group behind after a "successful" teardown. No-op on Linux and macOS.
export MSYS_NO_PATHCONV=1

FUNC=${FUNC_NAME:-servicenow-mcp}
REGION=${AWS_REGION:-us-east-1}
ROLE=${ROLE_NAME:-${FUNC}-role}
POLICY=arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole
LOG_GROUP="/aws/lambda/$FUNC"

# This script deletes things. Anything that isn't exactly --dry-run is a typo, not consent:
# treating an unrecognised argument as "go ahead and delete" is how --dryrun wipes a deployment.
case "${1:-}" in
  --dry-run)
    echo "would delete, if they exist:"
    echo "  lambda function url + function  $FUNC ($REGION)"
    echo "  log group                       $LOG_GROUP"
    echo "  iam role                        $ROLE"
    echo "  local                           .lambda-build/ .lambda-build.zip"
    exit 0 ;;
  "") ;;
  *) echo "unknown argument: $1 (expected --dry-run or nothing)"; exit 1 ;;
esac

# The URL config goes first: deleting the function orphans it otherwise.
aws lambda delete-function-url-config --region "$REGION" --function-name "$FUNC" 2>/dev/null \
  && echo "deleted function url" || true
aws lambda delete-function --region "$REGION" --function-name "$FUNC" 2>/dev/null \
  && echo "deleted function $FUNC" || true

# Lambda creates the log group on first invoke and never removes it.
aws logs delete-log-group --region "$REGION" --log-group-name "$LOG_GROUP" 2>/dev/null \
  && echo "deleted log group $LOG_GROUP" || true

# A role cannot be deleted while a policy is attached, and the deploy only ever attaches this one.
# If someone attached another, delete-role returns DeleteConflict -- say so and carry on rather
# than aborting the script, which would skip the local cleanup below and fail again every re-run.
if aws iam get-role --role-name "$ROLE" >/dev/null 2>&1; then
  aws iam detach-role-policy --role-name "$ROLE" --policy-arn "$POLICY" 2>/dev/null || true
  if aws iam delete-role --role-name "$ROLE" 2>/dev/null; then
    echo "deleted role $ROLE"
  else
    echo "could not delete role $ROLE -- check for extra attached or inline policies"
  fi
fi

rm -rf .lambda-build .lambda-build.zip
echo "Teardown complete."
