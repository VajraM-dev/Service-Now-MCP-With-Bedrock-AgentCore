#!/usr/bin/env bash
# Deploy the ServiceNow MCP server to Azure Functions (Flex Consumption).
#
#   SERVICENOW_INSTANCE_URL=https://devXXXXX.service-now.com ./deploy-azure.sh
#
# server.py is unmodified; function_app.py hands its ASGI app to the Functions host.
# Re-runnable: creates on the first pass, updates on every one after.
#
# The resource group is SHARED and holds live resources (AI Search, a Foundry account and
# project, APIM, a bot service). This script creates exactly two resources, tags both, and
# touches nothing else. It never creates or deletes the group itself.
set -euo pipefail
cd "$(dirname "$0")"

# Git Bash rewrites any argument starting with "/" into a Windows path, which mangles Azure
# resource IDs. No-op on Linux and macOS.
export MSYS_NO_PATHCONV=1

# Required, with no default on purpose. A script that creates resources should never guess which
# group to create them in, and a baked-in default is both a footgun and somebody's infrastructure
# name published in a public repo.
: "${AZURE_RESOURCE_GROUP:?set AZURE_RESOURCE_GROUP -- the existing resource group to deploy into}"
RG=$AZURE_RESOURCE_GROUP
LOCATION=${AZURE_LOCATION:-eastus2}
# 3.13, not 3.11: the exported requirements pin azure-functions by python_full_version (1.x below
# 3.13, 2.x at and above), so a runtime that differs from the local interpreter ships a different
# major than test_function_app.py exercises. 3.13 also runs to Oct 2029 against 3.11's Oct 2027.
RUNTIME_VERSION=3.13
TAG_KEY=created-by
TAG_VAL=servicenow-mcp-deploy
BUILD=.azure-build
ZIP=.azure-build.zip

: "${SERVICENOW_INSTANCE_URL:?set SERVICENOW_INSTANCE_URL, e.g. https://dev12345.service-now.com}"
# The value is read by server.py at import time and interpolated into every ServiceNow URL.
# Require a bare https host so a stray path or query cannot redirect the calls somewhere else.
[[ $SERVICENOW_INSTANCE_URL =~ ^https://[A-Za-z0-9.-]+/?$ ]] || {
  echo "SERVICENOW_INSTANCE_URL must be a bare https host, e.g. https://dev12345.service-now.com"
  exit 1
}

command -v az >/dev/null || { echo "az CLI not found"; exit 1; }
SUB_ID=$(az account show --query id -o tsv)
SUB_NAME=$(az account show --query name -o tsv)

# A function app name is a public DNS label on azurewebsites.net, so a fixed one collides with
# every other tenant that had the same idea. Deriving the suffix from subscription + group keeps
# it unique, stable across re-runs, and identical in teardown-azure.sh.
SUFFIX=$(python -c "import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:6])" \
           "$SUB_ID/$RG")
APP=${AZURE_FUNCTIONAPP_NAME:-servicenow-mcp-$SUFFIX}
STORAGE=${AZURE_STORAGE_NAME:-stsnowmcp$SUFFIX}   # 3-24 chars, lowercase alphanumeric only

echo "subscription : $SUB_NAME ($SUB_ID)"
echo "group        : $RG ($LOCATION)   [existing, shared -- not created, not deleted]"
echo "function app : $APP"
echo "storage      : $STORAGE"
echo

[[ $(az group exists -n "$RG") == true ]] || {
  echo "resource group $RG does not exist. This script will not create one -- check AZURE_RESOURCE_GROUP."
  exit 1
}

# Refuse to adopt a resource this script did not create. Without this an unlucky name collision
# inside a shared group would silently reconfigure, and later delete, something that isn't ours.
assert_ours() {   # $1 = human label, $2... = an `az ... show` command
  local label=$1; shift
  local tags
  tags=$("$@" --query "tags.\"$TAG_KEY\"" -o tsv 2>/dev/null) || return 0   # absent: fine, we create it
  [[ -z $tags ]] && tags="<none>"
  [[ $tags == "$TAG_VAL" ]] && return 0
  echo "refusing to touch existing $label: $TAG_KEY is $tags, expected $TAG_VAL"
  echo "something else owns that name. Set AZURE_FUNCTIONAPP_NAME / AZURE_STORAGE_NAME and retry."
  exit 1
}
assert_ours "storage account $STORAGE" az storage account show -g "$RG" -n "$STORAGE"
assert_ours "function app $APP"        az functionapp show     -g "$RG" -n "$APP"

# --- package ---------------------------------------------------------------
# No local install: Flex Consumption builds the wheels itself from requirements.txt, on the
# Linux image that will run them. requirements.txt is generated into the build directory rather
# than the working tree -- it is gitignored, and a stale committed copy is how a deploy quietly
# ships the wrong dependency set.
rm -rf "$BUILD" "$ZIP"
mkdir -p "$BUILD"
uv export -q --format requirements-txt --no-hashes --no-dev --no-emit-project --group azure \
  -o "$BUILD/requirements.txt"
cp server.py function_app.py host.json "$BUILD/"

# Git Bash has no `zip`. Python's zipfile is already a dependency of nothing and always present.
python - "$BUILD" "$ZIP" <<'PY'
import os, sys, zipfile

src, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for name in sorted(os.listdir(src)):
        z.write(os.path.join(src, name), name)
print(f"package: {os.path.getsize(out) / 1e3:.0f} kB ({len(os.listdir(src))} files)")
PY

# --- storage ---------------------------------------------------------------
# Its own account, not the group's existing one. The Functions host writes its own containers,
# queues and host locks into whatever storage it is given; pointing it at a shared account mixes
# runtime state into someone else's data and makes teardown ambiguous.
if az storage account show -g "$RG" -n "$STORAGE" >/dev/null 2>&1; then
  echo "storage $STORAGE already exists"
else
  echo "creating storage $STORAGE"
  az storage account create -g "$RG" -n "$STORAGE" -l "$LOCATION" \
    --sku Standard_LRS --kind StorageV2 --min-tls-version TLS1_2 \
    --allow-blob-public-access false --tags "$TAG_KEY=$TAG_VAL" -o none
fi

# --- function app ----------------------------------------------------------
# --disable-app-insights: reusing the group's App Insights would mix our telemetry into theirs
# and could not be cleanly removed. Flex runs fine without it; logs still reach the platform.
if az functionapp show -g "$RG" -n "$APP" >/dev/null 2>&1; then
  echo "function app $APP already exists"
else
  echo "creating function app $APP"
  az functionapp create -g "$RG" -n "$APP" --storage-account "$STORAGE" \
    --flexconsumption-location "$LOCATION" --runtime python \
    --runtime-version "$RUNTIME_VERSION" --disable-app-insights true \
    --tags "$TAG_KEY=$TAG_VAL" -o none
fi

# `az functionapp create` quietly makes a third resource: an implicit FC1 plan named
# ASP-<group>-xxxx, left untagged. Untagged means teardown refuses it, which would strand an empty
# Flex plan in someone else's group forever. Tag it -- but only when it is unmistakably ours: Flex
# tier, hosting exactly the one app we just made.
PLAN=$(az functionapp show -g "$RG" -n "$APP" \
         --query "properties.serverFarmId || serverFarmId" -o tsv)
PLAN=${PLAN##*/}
if [[ -n $PLAN ]]; then
  PLAN_TAG=$(az appservice plan show -g "$RG" -n "$PLAN" --query "tags.\"$TAG_KEY\"" -o tsv)
  PLAN_SOLE=$(az appservice plan show -g "$RG" -n "$PLAN" \
    --query "((properties.numberOfSites || numberOfSites) == \`1\`) && sku.tier == 'FlexConsumption'" -o tsv)
  if [[ $PLAN_TAG == "$TAG_VAL" ]]; then
    echo "plan $PLAN already tagged"
  elif [[ -n $PLAN_TAG ]]; then
    echo "plan $PLAN carries $TAG_KEY=$PLAN_TAG -- not ours, leaving it untouched"
  elif [[ $PLAN_SOLE == true ]]; then
    # merge, not replace: az resource tag would wipe any tags someone else put there.
    az tag update --resource-id "$(az appservice plan show -g "$RG" -n "$PLAN" --query id -o tsv)" \
      --operation merge --tags "$TAG_KEY=$TAG_VAL" -o none
    echo "tagged plan $PLAN"
  else
    echo "plan $PLAN hosts other apps -- leaving it untouched (teardown will not remove it)"
  fi
fi

# server.py reads this at import. Missing, the worker fails to import function_app and every
# request answers 500 with nothing useful in the body -- so set it before pushing the code.
az functionapp config appsettings set -g "$RG" -n "$APP" \
  --settings "SERVICENOW_INSTANCE_URL=$SERVICENOW_INSTANCE_URL" -o none
echo "set SERVICENOW_INSTANCE_URL"

# --- publish ---------------------------------------------------------------
echo "deploying (remote build -- pip install runs on the Flex image, takes a minute)"
# --timeout: the default status poll gives up early enough that a slow remote build surfaces as
# `GatewayTimeout ... Microsoft.Web did not respond`, which says nothing about whether the code
# landed. Observed once here. The deploy is idempotent, so the fix for one is to re-run it.
az functionapp deployment source config-zip -g "$RG" -n "$APP" --src "$ZIP" --build-remote true \
  --timeout 600 -o none

# az 2.81 returns Flex apps in the nested ARM shape, so defaultHostName is under properties and a
# top-level query silently yields "" -- the deploy then prints "https:///mcp" and looks broken when
# it isn't. Ask for both: `||` takes the first non-null, so this survives either shape.
URL="https://$(az functionapp show -g "$RG" -n "$APP" \
                --query "properties.defaultHostName || defaultHostName" -o tsv)/mcp"

echo
echo "Deployed. MCP endpoint:"
echo "  $URL"
echo
echo "Test it:"
echo "  MCP_URL=$URL SERVICENOW_TOKEN=\$SERVICENOW_TOKEN uv run test_client.py"
echo
echo "Remove everything this created:"
echo "  ./teardown-azure.sh --dry-run"
