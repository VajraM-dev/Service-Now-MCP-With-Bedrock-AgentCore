#!/usr/bin/env bash
# Remove every Azure resource deploy-azure.sh created. Idempotent.
#   ./teardown-azure.sh            # delete
#   ./teardown-azure.sh --dry-run  # list what would go
#
# The resource group is shared and holds live resources that are not ours. This script therefore
# deletes by exact name, refuses anything not carrying the deploy's tag, and never touches the
# group itself -- there is deliberately no `az group delete` anywhere in this file.
set -euo pipefail
cd "$(dirname "$0")"

export MSYS_NO_PATHCONV=1

# Required, no default: the deploy derives resource names from this value, so a teardown that
# guessed a different group would look for names that never existed and report a clean sweep.
: "${AZURE_RESOURCE_GROUP:?set AZURE_RESOURCE_GROUP -- the same group deploy-azure.sh used}"
RG=$AZURE_RESOURCE_GROUP
TAG_KEY=created-by
TAG_VAL=servicenow-mcp-deploy

command -v az >/dev/null || { echo "az CLI not found"; exit 1; }
SUB_ID=$(az account show --query id -o tsv)
SUFFIX=$(python -c "import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:6])" \
           "$SUB_ID/$RG")
APP=${AZURE_FUNCTIONAPP_NAME:-servicenow-mcp-$SUFFIX}
STORAGE=${AZURE_STORAGE_NAME:-stsnowmcp$SUFFIX}

# This script deletes things. Anything that isn't exactly --dry-run is a typo, not consent:
# treating an unrecognised argument as "go ahead and delete" is how --dryrun wipes a deployment.
DRY=false
case "${1:-}" in
  --dry-run) DRY=true ;;
  "") ;;
  *) echo "unknown argument: $1 (expected --dry-run or nothing)"; exit 1 ;;
esac

echo "group        : $RG   [shared -- never deleted]"
echo "function app : $APP"
echo "storage      : $STORAGE"
echo

# Delete only if it exists AND carries our tag. An untagged resource of the same name belongs to
# somebody else; in a shared group that is the difference between a teardown and an incident.
drop() {   # $1 = label, $2 = show command as a string, $3 = delete command as a string
  local label=$1 show=$2 del=$3 tags
  if ! tags=$(eval "$show --query 'tags.\"$TAG_KEY\"' -o tsv" 2>/dev/null); then
    echo "skip   $label (not found)"
    return 0
  fi
  if [[ $tags != "$TAG_VAL" ]]; then
    echo "REFUSE $label -- $TAG_KEY is '${tags:-<none>}', not '$TAG_VAL'. Not ours; leaving it."
    return 0
  fi
  if $DRY; then
    echo "would delete $label"
    return 0
  fi
  eval "$del" >/dev/null
  echo "deleted $label"
}

# The app goes before its storage: the Functions host writes host locks into the account, and
# deleting the account first leaves the app running and erroring instead of simply gone.
drop "function app $APP" \
     "az functionapp show -g '$RG' -n '$APP'" \
     "az functionapp delete -g '$RG' -n '$APP'"

# The Flex plan `az functionapp create` makes implicitly. Found by tag rather than by the app's
# serverFarmId, so a re-run still finds it after the app is already gone. It has to go after the
# app: a plan with a site on it cannot be deleted.
for plan in $(az appservice plan list -g "$RG" --query "[?tags.\"$TAG_KEY\"=='$TAG_VAL'].name" -o tsv); do
  drop "app service plan $plan" \
       "az appservice plan show -g '$RG' -n '$plan'" \
       "az appservice plan delete -g '$RG' -n '$plan' --yes"
done

drop "storage account $STORAGE" \
     "az storage account show -g '$RG' -n '$STORAGE'" \
     "az storage account delete -g '$RG' -n '$STORAGE' --yes"

if $DRY; then
  echo "would delete local .azure-build/ .azure-build.zip"
  exit 0
fi

rm -rf .azure-build .azure-build.zip
echo
echo "Teardown complete. Remaining resources in $RG are not ours:"
az resource list -g "$RG" --query "[].name" -o tsv | sed 's/^/  /'
