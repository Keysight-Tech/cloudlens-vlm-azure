#!/usr/bin/env bash
# =============================================================================
#  Keysight CloudLens vLM  -  Premium Azure Deployment Wizard
# =============================================================================
#  Interactive, first-class deployer for the CloudLens Virtual License Manager
#  on Azure. It asks a few friendly questions, builds the managed image if you
#  need one, creates your vLM VMs, waits until the vLM is live, verifies the
#  login, and hands back a clean access summary.
#
#  Works in Azure Commercial AND Azure Government.
#
#  Run it:
#     ./deploy-cloudlens-vlm-azure.sh                 # full interactive wizard
#     ./deploy-cloudlens-vlm-azure.sh --subscription <id>
#     ./deploy-cloudlens-vlm-azure.sh --yes ...       # accept defaults
#
#  Requirements: Azure CLI (az), qemu-img (only if building from a .qcow2).
# =============================================================================
set -uo pipefail

if [[ -t 1 ]]; then
  R=$'\033[0m'; B=$'\033[1m'; DIM=$'\033[2m'
  RED=$'\033[38;5;197m'; GRN=$'\033[38;5;42m'; CYN=$'\033[38;5;44m'
  YEL=$'\033[38;5;220m'; NAVY=$'\033[38;5;68m'; GREY=$'\033[38;5;245m'
else R=""; B=""; DIM=""; RED=""; GRN=""; CYN=""; YEL=""; NAVY=""; GREY=""; fi

banner(){
  printf '\n%s' "$RED"
  printf '  ╔══════════════════════════════════════════════════════════════╗\n'
  printf '  ║                                                              ║\n'
  printf '  ║      %sKEYSIGHT%s   CloudLens vLM   %sAzure Deployment Wizard%s    %s║\n' "$B$YEL" "$R$RED" "$B" "$R$RED" "$RED"
  printf '  ║                                                              ║\n'
  printf '  ╚══════════════════════════════════════════════════════════════╝%s\n\n' "$R"
}
hr(){ printf '  %s────────────────────────────────────────────────────────────%s\n' "$GREY" "$R"; }
step(){ printf '\n  %s%s  %s%s\n' "$B$NAVY" "$1" "$2" "$R"; }
ok(){   printf '  %s✔%s %s\n' "$GRN" "$R" "$1"; }
warn(){ printf '  %s▲%s %s\n' "$YEL" "$R" "$1"; }
fail(){ printf '  %s✘ %s%s\n' "$RED" "$1" "$R"; exit 1; }
note(){ printf '     %s%s%s\n' "$DIM" "$1" "$R"; }
ask(){ local __v=$1 __p=$2 __d=${3:-} __in
  if $ASSUME_YES && [[ -n "$__d" ]]; then printf -v "$__v" '%s' "$__d"; printf '  %s?%s %s %s[%s]%s\n' "$CYN" "$R" "$__p" "$DIM" "$__d" "$R"; return; fi
  if [[ -n "$__d" ]]; then read -r -p "  ${CYN}?${R} ${__p} ${DIM}[${__d}]${R}: " __in; else read -r -p "  ${CYN}?${R} ${__p}: " __in; fi
  printf -v "$__v" '%s' "${__in:-$__d}"; }
menu(){ local __v=$1 __p=$2 __def=$3; shift 3; local opts=("$@") i
  printf '  %s?%s %s\n' "$CYN" "$R" "$__p"
  for i in "${!opts[@]}"; do local lbl=${opts[$i]%%|*}; local mark=""
    [[ $((i+1)) -eq $__def ]] && mark=" ${GRN}(recommended)${R}"
    printf '      %s%d)%s %s%s\n' "$B" $((i+1)) "$R" "$lbl" "$mark"; done
  local __c; if $ASSUME_YES; then __c=$__def; printf '     %schose %d%s\n' "$DIM" "$__def" "$R"
  else read -r -p "     select [${__def}]: " __c; __c=${__c:-$__def}; fi
  printf -v "$__v" '%s' "${opts[$((__c-1))]##*|}"; }
confirm(){ $ASSUME_YES && return 0; local a; read -r -p "  ${CYN}?${R} $1 ${DIM}[y/N]${R}: " a; [[ "$a" == [Yy]* ]]; }
readlines(){ local __arr=$1 __l; eval "$__arr=()"; while IFS= read -r __l; do [[ -n "$__l" ]] && eval "$__arr+=(\"\$__l\")"; done; }

SUB=""; LOC=""; ASSUME_YES=false; IMAGE=""
while [[ $# -gt 0 ]]; do case "$1" in
  --subscription) SUB="$2"; shift 2;;
  --location) LOC="$2"; shift 2;;
  --image) IMAGE="$2"; shift 2;;
  --yes|-y) ASSUME_YES=true; shift;;
  -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
  *) echo "unknown arg: $1"; exit 1;;
esac; done
az_(){ az "$@"; }

banner

# ---- 1. Azure cloud + auth -------------------------------------------------
step "1." "Choose your Azure cloud"
CURCLOUD=$(az cloud show --query name -o tsv 2>/dev/null)
menu CLOUD "Which Azure cloud are you deploying to?" 1 \
  "Azure Commercial   (current: ${CURCLOUD})|AzureCloud" \
  "Azure Government   (usgovvirginia, usgovtexas ...)|AzureUSGovernment"
if [[ "$CLOUD" != "$CURCLOUD" ]]; then
  warn "Switch clouds and sign in, then re-run:"
  note "az cloud set --name $CLOUD && az login"
  fail "set the cloud and authenticate first"
fi
note "checking credentials ..."
[[ -n "$SUB" ]] && az account set --subscription "$SUB" 2>/dev/null
ACCT=$(az account show -o json 2>/dev/null) || { warn "not signed in."; note "az login   (or: az login --use-device-code)"; fail "authenticate and re-run"; }
SUBID=$(python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])' <<<"$ACCT")
SUBNAME=$(python3 -c 'import json,sys;print(json.load(sys.stdin)["name"])' <<<"$ACCT")
ok "Cloud ${B}${CLOUD}${R}   subscription ${B}${SUBNAME}${R}"

# ---- 2. location + resource group ------------------------------------------
step "2." "Location and resource group"
[[ -z "$LOC" ]] && ask LOC "Azure region (location)" "eastus2"
ask RG "Resource group (created if new)" "cloudlens-vlm-rg"
az_ group show -n "$RG" >/dev/null 2>&1 || { note "creating resource group $RG"; az_ group create -n "$RG" -l "$LOC" -o none; }
ok "resource group $RG ($LOC)"

# ---- 3. image: reuse or build ----------------------------------------------
step "3." "vLM image (managed image)"
readlines IMGS < <(az_ image list -g "$RG" --query "[?contains(name,'vLM') || contains(name,'vlm')].[name,id]" -o tsv 2>/dev/null)
IMG_ID=""
if [[ ${#IMGS[@]} -gt 0 && -n "${IMGS[0]}" ]]; then
  ok "found existing vLM images in $RG:"; for e in "${IMGS[@]}"; do note "$e"; done
  DEF=$(awk '{print $2}' <<<"${IMGS[0]}"); DEFN=$(awk '{print $1}' <<<"${IMGS[0]}")
  menu CHO "Use an existing image or build a fresh one?" 1 \
    "Use existing: $DEFN|$DEF" "Build a new image from the vLM VHD|BUILD"
  IMG_ID="$CHO"
else
  note "no vLM image found in this resource group"; IMG_ID="BUILD"
fi
if [[ "$IMG_ID" == "BUILD" ]]; then
  [[ -z "$IMAGE" ]] && ask IMAGE "Path to the vLM image (.vhd or .qcow2)" "$HOME/Downloads/CloudLens-vLM-1.7.vhd"
  [[ -f "$IMAGE" ]] || fail "image not found: $IMAGE"
  step " " "Building the managed image (uploads the VHD; can take a while)"
  ENGINE="$(dirname "$0")/create-cloudlens-vlm-image-azure.sh"
  [[ -x "$ENGINE" ]] || fail "engine not found beside this script: create-cloudlens-vlm-image-azure.sh"
  BA=(--image "$IMAGE" --resource-group "$RG" --location "$LOC"); [[ -n "$SUB" ]] && BA+=(--subscription "$SUB")
  IMG_ID=$("$ENGINE" "${BA[@]}" | tee /dev/stderr | awk '/Image id:/{print $3; exit}')
  [[ "$IMG_ID" == /subscriptions/* ]] || fail "image build did not return an id"
fi
ok "using image ${B}${IMG_ID##*/}${R}"

# ---- 4. VM size + count ----------------------------------------------------
step "4." "VM size and count"
menu VMSIZE "VM size for each vLM" 2 \
  "Standard_B2s      2 vCPU   4 GB   - minimal / burstable|Standard_B2s" \
  "Standard_D2s_v3   2 vCPU   8 GB   - recommended (matches the appliance)|Standard_D2s_v3" \
  "Standard_D2as_v5  2 vCPU   8 GB   - AMD general purpose|Standard_D2as_v5" \
  "Standard_D4s_v3   4 vCPU  16 GB   - higher throughput|Standard_D4s_v3" \
  "custom (type your own)|custom"
[[ "$VMSIZE" == custom ]] && ask VMSIZE "Enter the VM size" "Standard_D2s_v3"
ask COUNT "How many vLM VMs?" "1"
[[ "$COUNT" =~ ^[0-9]+$ ]] || fail "count must be a number"

# ---- 5. admin login for the VM ---------------------------------------------
step "5." "Admin access to the VM"
ask ADMIN "Admin username for the VM OS" "azureuser"
SSHKEY="$HOME/.ssh/id_rsa.pub"
if [[ ! -f "$SSHKEY" ]]; then
  note "no SSH key at $SSHKEY; generating one"
  ssh-keygen -q -t rsa -b 4096 -f "$HOME/.ssh/id_rsa" -N "" 2>/dev/null || true
fi
ask SSHKEY "Path to your SSH public key" "$SSHKEY"
[[ -f "$SSHKEY" ]] || fail "SSH public key not found: $SSHKEY"

# ---- 6. who can reach the vLM ----------------------------------------------
MYIP=$(curl -s https://checkip.amazonaws.com 2>/dev/null)
step "6." "Who can reach the vLM"
menu ACCESS "Allow HTTPS (443) and SSH (22) from" 1 \
  "Just my IP  ${MYIP}/32  (safest)|${MYIP}/32" \
  "A CIDR I will type|custom" \
  "Anywhere 0.0.0.0/0  (not recommended)|Internet"
[[ "$ACCESS" == custom ]] && ask ACCESS "Enter allowed CIDR" "${MYIP}/32"

# ---- 7. review -------------------------------------------------------------
step "7." "Review"
hr
printf '     %-16s %s\n' "Cloud"         "$CLOUD / $LOC"
printf '     %-16s %s\n' "Subscription"  "$SUBNAME"
printf '     %-16s %s\n' "Resource group" "$RG"
printf '     %-16s %s\n' "Image"         "${IMG_ID##*/}"
printf '     %-16s %s\n' "VM size"       "$VMSIZE"
printf '     %-16s %s\n' "How many"      "$COUNT"
printf '     %-16s %s\n' "Admin user"    "$ADMIN"
printf '     %-16s %s\n' "Access from"   "$ACCESS"
hr
confirm "Create now?" || { warn "cancelled; nothing created"; exit 0; }

# ---- 8. create + wait until live -------------------------------------------
step "8." "Creating ${COUNT} vLM VM(s)"
NAMES=""
for n in $(seq 1 "$COUNT"); do
  VN="cloudlens-vlm-$(date +%s 2>/dev/null || echo $n)-$n"
  printf '     %s...%s creating %s\n' "$DIM" "$R" "$VN"
  az_ vm create -g "$RG" -n "$VN" --image "$IMG_ID" --size "$VMSIZE" \
     --admin-username "$ADMIN" --ssh-key-values "$SSHKEY" \
     --public-ip-sku Standard --nsg-rule NONE --os-disk-size-gb 32 \
     --tags Product=CloudLens-vLM -o none 2>/dev/null || fail "vm create failed for $VN"
  # scope the NSG to the allowed source for 443 and 22
  for pr in "vlm-https 443 300" "vlm-ssh 22 310"; do
    set -- $pr
    az_ network nsg rule create -g "$RG" --nsg-name "${VN}NSG" -n "$1" \
      --priority "$3" --access Allow --protocol Tcp --direction Inbound \
      --source-address-prefixes "$ACCESS" --destination-port-ranges "$2" -o none 2>/dev/null
  done
  NAMES="$NAMES $VN"
done
ok "created:$NAMES"

step "9." "Bringing the vLM online (waits until the web UI answers)"
printf '\n  %s================ Deployment summary ================%s\n\n' "$GRN$B" "$R"
ALL_LIVE=true
for VN in $NAMES; do
  pub=$(az_ vm show -d -g "$RG" -n "$VN" --query publicIps -o tsv 2>/dev/null)
  prv=$(az_ vm show -d -g "$RG" -n "$VN" --query privateIps -o tsv 2>/dev/null)
  printf '  %s%s%s  %swaiting for vLM UI on https://%s%s ' "$B" "$VN" "$R" "$DIM" "$pub" "$R"
  status="still initializing"; scol="$YEL"
  for i in $(seq 1 48); do
    code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "https://$pub/" 2>/dev/null)
    if [ "$code" = "200" ] || [ "$code" = "302" ]; then
      login=$(curl -sk --max-time 6 -X POST --data-urlencode "userid=admin" --data-urlencode "password=admin" "https://$pub/rest/license/login" 2>/dev/null)
      case "$login" in *'"success":true'*) status="LIVE - login verified (admin/admin)"; scol="$GRN";; *) status="LIVE - web UI up"; scol="$GRN";; esac
      break
    fi
    printf '.'; sleep 10
  done
  [ "$scol" = "$YEL" ] && ALL_LIVE=false
  printf '\n'
  printf '     %sStatus %s  %s%s%s\n' "$CYN" "$R" "$scol" "$status" "$R"
  printf '     %svLM UI %s   https://%s\n' "$CYN" "$R" "$pub"
  printf '     %sLogin  %s   admin / admin   %s(change on first login)%s\n' "$CYN" "$R" "$DIM" "$R"
  printf '     %sPrivate%s   %s   %s(point your vPBs here to license)%s\n\n' "$CYN" "$R" "$prv" "$DIM" "$R"
done
if $ALL_LIVE; then ok "All vLM VMs are LIVE and reachable."
else warn "Some VMs are still initializing; the vLM app can take a few minutes."; fi
note "Teardown:  az group delete -n $RG --yes --no-wait   (removes everything in the group)"
printf '\n  %sDone.%s\n\n' "$GRN$B" "$R"
