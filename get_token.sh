#!/usr/bin/env bash
# Dev convenience only -- the server never does OAuth, it just forwards whatever token the
# caller sends. This mints one so there is something to test with.
#   eval "$(./get_token.sh)"   # sets SERVICENOW_TOKEN in the current shell
# Credentials are prompted, never stored.
set -euo pipefail
cd "$(dirname "$0")"

set -a; . ./.env; set +a
: "${SERVICENOW_INSTANCE_URL:?missing in .env}"
: "${SN_CLIENT_ID:?add SN_CLIENT_ID to .env (Application Registry > mcp-client)}"
: "${SN_CLIENT_SECRET:?add SN_CLIENT_SECRET to .env}"

# From .env if present, else prompted.
[[ -n "${SN_USERNAME:-}" ]] || read -rp  "ServiceNow username: " SN_USERNAME </dev/tty
[[ -n "${SN_PASSWORD:-}" ]] || { read -rsp "ServiceNow password: " SN_PASSWORD </dev/tty; echo >&2; }

RESP=$(curl -sS -X POST "${SERVICENOW_INSTANCE_URL%/}/oauth_token.do" \
  --data-urlencode grant_type=password \
  --data-urlencode "client_id=$SN_CLIENT_ID" \
  --data-urlencode "client_secret=$SN_CLIENT_SECRET" \
  --data-urlencode "username=$SN_USERNAME" \
  --data-urlencode "password=$SN_PASSWORD")

TOKEN=$(python -c "import json,sys; print(json.load(sys.stdin).get('access_token',''))" <<<"$RESP")
[[ -n "$TOKEN" ]] || { echo "token request failed: $RESP" >&2; exit 1; }
echo "export SERVICENOW_TOKEN=$TOKEN"
