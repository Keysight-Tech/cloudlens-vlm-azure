#!/usr/bin/env bash
# =============================================================================
# create-cloudlens-vlm-image-azure.sh
# Build an Azure Managed Image for the Keysight CloudLens Virtual License
# Manager (vLM) from a source appliance image, in Azure Commercial or Azure
# Government.
#
# Flow: convert to fixed VHD -> upload to a storage blob -> managed disk ->
# managed image. Cloud-aware (AzureCloud or AzureUSGovernment). Idempotent.
#
# USAGE
#   ./create-cloudlens-vlm-image-azure.sh \
#       --image ~/Downloads/CloudLens-vLM-1.7.vhd \
#       --resource-group cloudlens-vlm-rg --location eastus2
#   [--subscription <id>] [--image-name NAME] [--dry-run]
#
# REQUIREMENTS: Azure CLI (az), qemu-img (only if the source is qcow2).
# =============================================================================
set -uo pipefail

IMAGE=""; RG=""; LOC=""; SUB=""; IMG_NAME="CloudLens-vLM-1.7"; DRY=false
while [[ $# -gt 0 ]]; do case "$1" in
  --image) IMAGE="$2"; shift 2;;
  --resource-group|-g) RG="$2"; shift 2;;
  --location|-l) LOC="$2"; shift 2;;
  --subscription) SUB="$2"; shift 2;;
  --image-name) IMG_NAME="$2"; shift 2;;
  --dry-run) DRY=true; shift;;
  -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
  *) echo "unknown arg: $1" >&2; exit 1;;
esac; done
[[ -z "$IMAGE" ]] && { echo "ERROR: --image required" >&2; exit 1; }
[[ -z "$RG"    ]] && { echo "ERROR: --resource-group required" >&2; exit 1; }
[[ -z "$LOC"   ]] && { echo "ERROR: --location required" >&2; exit 1; }
[[ -f "$IMAGE" ]] || { echo "ERROR: image not found: $IMAGE" >&2; exit 1; }

AZ=(az); [[ -n "$SUB" ]] && az account set --subscription "$SUB" 2>/dev/null
say(){ printf '\033[0;34m==>\033[0m %s\n' "$*"; }
ok(){  printf '\033[0;32m[ok]\033[0m %s\n' "$*"; }
run(){ if $DRY; then echo "  DRY: $*"; else "$@"; fi; }

# 0. identity + which Azure cloud
CLOUD=$(az cloud show --query name -o tsv 2>/dev/null)
ACCT=$("${AZ[@]}" account show --query '{name:name,id:id}' -o json 2>/dev/null) || { echo "ERROR: run 'az login' first" >&2; exit 1; }
say "Cloud $CLOUD   subscription $(printf '%s' "$ACCT" | python3 -c 'import json,sys;print(json.load(sys.stdin)["name"])')"

# 1. convert to a FIXED VHD (Azure requires fixed, MB-aligned) if needed
EXT="${IMAGE##*.}"; UPLOAD="$IMAGE"
if [[ "$EXT" == "qcow2" ]]; then
  command -v qemu-img >/dev/null || { echo "ERROR: qemu-img needed to convert qcow2" >&2; exit 1; }
  UPLOAD="${IMAGE%.qcow2}.vhd"
  if [[ ! -f "$UPLOAD" ]]; then
    say "Converting qcow2 -> fixed VHD (Azure format)"
    run qemu-img convert -f qcow2 -O vpc -o subformat=fixed,force_size "$IMAGE" "$UPLOAD"
  fi
  ok "VHD ready: $UPLOAD"
elif [[ "$EXT" != "vhd" ]]; then
  echo "ERROR: Azure needs a .vhd (fixed) or .qcow2 source; got .$EXT" >&2; exit 1
fi
BLOB="$(basename "$UPLOAD")"

# 2. resource group
say "Resource group $RG ($LOC)"
"${AZ[@]}" group show -n "$RG" >/dev/null 2>&1 || run "${AZ[@]}" group create -n "$RG" -l "$LOC" -o none
ok "resource group ready"

# 3. storage account + container
SA="clvlm$(printf '%s' "$RG$ACCT" | md5 2>/dev/null | cut -c1-10 || echo store$$)"
SA=$(echo "$SA" | tr -cd 'a-z0-9' | cut -c1-24)
say "Storage account $SA"
"${AZ[@]}" storage account show -g "$RG" -n "$SA" >/dev/null 2>&1 || \
  run "${AZ[@]}" storage account create -g "$RG" -n "$SA" -l "$LOC" --sku Standard_LRS --kind StorageV2 -o none
KEY=$("${AZ[@]}" storage account keys list -g "$RG" -n "$SA" --query '[0].value' -o tsv 2>/dev/null)
"${AZ[@]}" storage container show --account-name "$SA" --account-key "$KEY" -n vhds >/dev/null 2>&1 || \
  run "${AZ[@]}" storage container create --account-name "$SA" --account-key "$KEY" -n vhds -o none
ok "storage ready"

# 4. upload the VHD (page blob)
say "Uploading $BLOB to blob (this can take a while for a large VHD)"
run "${AZ[@]}" storage blob upload --account-name "$SA" --account-key "$KEY" \
    --container-name vhds --type page --file "$UPLOAD" --name "$BLOB" --overwrite -o none
BLOB_URI="https://${SA}.blob.core.windows.net/vhds/${BLOB}"
[[ "$CLOUD" == "AzureUSGovernment" ]] && BLOB_URI="https://${SA}.blob.core.usgovcloudapi.net/vhds/${BLOB}"
ok "uploaded: $BLOB_URI"

# 5. managed disk from the blob
say "Creating managed disk from the VHD"
run "${AZ[@]}" disk create -g "$RG" -n "${IMG_NAME}-disk" --source "$BLOB_URI" \
    --os-type Linux --hyper-v-generation V1 -l "$LOC" -o none
DISK_ID=$("${AZ[@]}" disk show -g "$RG" -n "${IMG_NAME}-disk" --query id -o tsv 2>/dev/null)
ok "disk ready"

# 6. managed image from the disk
say "Creating managed image"
run "${AZ[@]}" image create -g "$RG" -n "$IMG_NAME" --os-type Linux \
    --source "$DISK_ID" --hyper-v-generation V1 -l "$LOC" -o none
IMG_ID=$("${AZ[@]}" image show -g "$RG" -n "$IMG_NAME" --query id -o tsv 2>/dev/null)

echo
echo "============================================================"
echo " Image ready:  $IMG_NAME"
echo " Image id:     ${IMG_ID:-<dry-run>}"
echo " Cloud:        $CLOUD   RG: $RG   Location: $LOC"
echo " Create a VM from it, then license the vPBs against its private IP."
echo "============================================================"
