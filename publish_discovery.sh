#!/usr/bin/env bash
# ServiceNow publishes a JWKS at /oauth_jwks.do but no OIDC discovery document, and AgentCore's
# customJWTAuthorizer requires one (it will not accept a bare JWKS URL). This publishes a minimal
# static discovery document pointing at ServiceNow's JWKS, served over CloudFront from a private
# S3 bucket -- no public bucket, no public access block disabled.
#
#   ./publish_discovery.sh          # create or update; prints the discovery URL
#   ./publish_discovery.sh --delete # tear it all down
set -euo pipefail
cd "$(dirname "$0")"

set -a; . ./.env; set +a
: "${SERVICENOW_INSTANCE_URL:?missing in .env}"
INSTANCE=${SERVICENOW_INSTANCE_URL%/}
REGION=${AWS_REGION:-us-east-1}
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
BUCKET=${DISCOVERY_BUCKET:-servicenow-mcp-oidc-$ACCOUNT}
REF="servicenow-mcp-oidc-$ACCOUNT"   # CloudFront CallerReference; stable so re-runs are idempotent
mkdir -p .oidc-tmp                   # AWS CLI on Windows cannot read Git Bash /tmp paths

dist_id() {
  aws cloudfront list-distributions \
    --query "DistributionList.Items[?Comment=='$REF'].Id | [0]" --output text 2>/dev/null \
    | grep -v '^None$' || true
}

if [[ "${1:-}" == "--delete" ]]; then
  ID=$(dist_id)
  if [[ -n "$ID" ]]; then
    ETAG=$(aws cloudfront get-distribution-config --id "$ID" --query ETag --output text)
    aws cloudfront get-distribution-config --id "$ID" --query DistributionConfig > .oidc-tmp/dc.json
    python -c "import json;d=json.load(open('.oidc-tmp/dc.json'));d['Enabled']=False;json.dump(d,open('.oidc-tmp/dc.json','w'))"
    echo "Disabling distribution $ID (CloudFront takes a few minutes to settle)..."
    ETAG=$(aws cloudfront update-distribution --id "$ID" --distribution-config file://.oidc-tmp/dc.json \
             --if-match "$ETAG" --query ETag --output text)
    aws cloudfront wait distribution-deployed --id "$ID"
    aws cloudfront delete-distribution --id "$ID" --if-match "$ETAG"
    echo "Deleted distribution $ID"
  fi
  OAC=$(aws cloudfront list-origin-access-controls \
          --query "OriginAccessControlList.Items[?Name=='$REF'].Id | [0]" --output text 2>/dev/null | grep -v '^None$' || true)
  if [[ -n "$OAC" ]]; then
    ETAG=$(aws cloudfront get-origin-access-control --id "$OAC" --query ETag --output text)
    aws cloudfront delete-origin-access-control --id "$OAC" --if-match "$ETAG" || true
  fi
  aws s3 rm "s3://$BUCKET" --recursive --region "$REGION" 2>/dev/null || true
  aws s3api delete-bucket --bucket "$BUCKET" --region "$REGION" 2>/dev/null || true
  echo "Teardown complete."
  exit 0
fi

# --- private bucket ---------------------------------------------------------
if ! aws s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
  aws s3api create-bucket --bucket "$BUCKET" --region "$REGION" \
    $([[ "$REGION" == "us-east-1" ]] || echo "--create-bucket-configuration LocationConstraint=$REGION") >/dev/null
  echo "Created private bucket $BUCKET"
fi

# issuer MUST equal the `iss` claim in the ServiceNow JWT or AgentCore rejects every token.
cat > .oidc-tmp/openid-configuration <<JSON
{
  "issuer": "$INSTANCE",
  "jwks_uri": "$INSTANCE/oauth_jwks.do",
  "authorization_endpoint": "$INSTANCE/oauth_auth.do",
  "token_endpoint": "$INSTANCE/oauth_token.do",
  "response_types_supported": ["code"],
  "subject_types_supported": ["public"],
  "id_token_signing_alg_values_supported": ["RS256"]
}
JSON
aws s3 cp .oidc-tmp/openid-configuration "s3://$BUCKET/.well-known/openid-configuration" \
  --content-type application/json --region "$REGION" >/dev/null
rm -f .oidc-tmp/openid-configuration

# --- origin access control --------------------------------------------------
OAC=$(aws cloudfront list-origin-access-controls \
        --query "OriginAccessControlList.Items[?Name=='$REF'].Id | [0]" --output text 2>/dev/null | grep -v '^None$' || true)
if [[ -z "$OAC" ]]; then
  OAC=$(aws cloudfront create-origin-access-control --origin-access-control-config \
    "{\"Name\":\"$REF\",\"SigningProtocol\":\"sigv4\",\"SigningBehavior\":\"always\",\"OriginAccessControlOriginType\":\"s3\"}" \
    --query 'OriginAccessControl.Id' --output text)
  echo "Created origin access control $OAC"
fi

# --- distribution -----------------------------------------------------------
ID=$(dist_id)
if [[ -z "$ID" ]]; then
  cat > .oidc-tmp/dist.json <<JSON
{
  "CallerReference": "$REF",
  "Comment": "$REF",
  "Enabled": true,
  "Origins": {"Quantity": 1, "Items": [{
    "Id": "s3-origin",
    "DomainName": "$BUCKET.s3.$REGION.amazonaws.com",
    "OriginAccessControlId": "$OAC",
    "S3OriginConfig": {"OriginAccessIdentity": ""}
  }]},
  "DefaultCacheBehavior": {
    "TargetOriginId": "s3-origin",
    "ViewerProtocolPolicy": "redirect-to-https",
    "CachePolicyId": "658327ea-f89d-4fab-a63d-7e88639e58f6",
    "AllowedMethods": {"Quantity": 2, "Items": ["GET", "HEAD"]}
  }
}
JSON
  ID=$(aws cloudfront create-distribution --distribution-config file://.oidc-tmp/dist.json \
         --query 'Distribution.Id' --output text)
  echo "Created distribution $ID"
fi
DOMAIN=$(aws cloudfront get-distribution --id "$ID" --query 'Distribution.DomainName' --output text)

# Only this distribution may read the bucket.
aws s3api put-bucket-policy --bucket "$BUCKET" --policy "{
  \"Version\": \"2012-10-17\",
  \"Statement\": [{
    \"Sid\": \"AllowCloudFrontRead\",
    \"Effect\": \"Allow\",
    \"Principal\": {\"Service\": \"cloudfront.amazonaws.com\"},
    \"Action\": \"s3:GetObject\",
    \"Resource\": \"arn:aws:s3:::$BUCKET/.well-known/*\",
    \"Condition\": {\"StringEquals\": {\"AWS:SourceArn\": \"arn:aws:cloudfront::$ACCOUNT:distribution/$ID\"}}
  }]
}"

echo "Waiting for CloudFront to deploy (this takes a few minutes)..."
aws cloudfront wait distribution-deployed --id "$ID"

DISCOVERY_URL="https://$DOMAIN/.well-known/openid-configuration"
echo
echo "Published: $DISCOVERY_URL"
curl -sf "$DISCOVERY_URL" | head -c 200; echo
echo
echo "Deploy against it with:"
echo "  AGENT_NAME=servicenow_incidents_jwt JWT_DISCOVERY_URL=$DISCOVERY_URL JWT_AUDIENCE=<oauth client id> ./deploy.sh"
