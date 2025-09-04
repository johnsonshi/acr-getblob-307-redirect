#!/usr/bin/env bash
# Minimal ACR OAuth + GET Blob 307 redirect demo
set -euo pipefail
trap 'echo "FAILED at line $LINENO: $BASH_COMMAND" >&2' ERR

LOCATION="westus"
PREFIX_MAXLEN=20

usage() {
  cat <<USAGE
Usage: $(basename "$0") <nameprefix> <Y|N>
  <nameprefix> : alphanumeric only; will be lowercased and suffixed with UTC datetime to ensure RG and ACR name uniqueness.
  <Y|N>        : create registry with dedicated data endpoint enabled? Y or N
Example: $(basename "$0") demo1 N
USAGE
}

[[ $# -eq 2 ]] || { usage; exit 2; }

# args
PREFIX_RAW="$1"
DDE_FLAG_RAW="$2"
PREFIX="$(printf %s "$PREFIX_RAW" | tr '[:upper:]' '[:lower:]')"
DDE_FLAG="$(printf %s "$DDE_FLAG_RAW" | tr '[:lower:]' '[:upper:]')"

[[ "$PREFIX" =~ ^[a-z0-9]+$ ]] || { echo "prefix must be alphanum" >&2; exit 2; }
(( ${#PREFIX} <= PREFIX_MAXLEN )) || { echo "prefix too long (<= $PREFIX_MAXLEN)" >&2; exit 2; }
[[ "$DDE_FLAG" == "Y" || "$DDE_FLAG" == "N" ]] || { echo "second arg must be Y or N" >&2; exit 2; }

echo "**********************************************************************************"
echo "***** Demo Script to Showcase ACR OAuth + GET Blob 307 Redirect ******************"
echo "Script Steps:"
echo "1) Entra authN → ACR authN  2) OAuth authZ  3) GetManifest  4) Get Blob 307 redirect URL"
echo "**********************************************************************************"
echo "For all ACRs across all SKUs and all registry network configurations,"
echo "when clients issue a 'GET Blob' operation to download a layer,"
echo "a 307 redirect URL is returned from the 'GET Blob' API request."
echo "All clients are expected to follow the 307 redirect URL to download layers (e.g. containerd, docker/podmand CLI already do this)."
echo "The 307 redirect URL behavior always works across all SKUs and all registry network configurations (confirmed by ACR engineering)."
echo "The validity of the 307 redirect URL is ****always 20 minutes****."
echo "Whether a registry has the following enabled or not has no bearing, and the 307 redirect URL behavior always applies."
echo " * Public network access enabled/disabled"
echo " * Registry-side IP firewall rules enabled/disabled"
echo " * Dedicated data endpoint enabled/disabled"
echo " * Private endpoint enabled/disabled"
echo "However, the URL pattern of the 307 redirect URL will be different depending on if the ACR has the "dedicated data endpoints" feature enabled."
echo "1. If dedicated data endpoints are not enabled,"
echo "   ACR will return a 307 redirect URL that **is a SAS URL** from an Azure Storage Account with the pattern '*.blob.core.windows.net'"
echo "   Take note the returned 307 redirect URL can be from **any Azure Storage Account** as the registry has **no dedicated data endpoint** for layer blob downloads."
echo "   This may complicate client-side firewall rule configurations as the Azure Storage Account (and the SAS URL wildcard prefix) cannot be known ahead of time."
echo "   As mentioned earlier, the SAS URL has a 20 minute validity."
echo "2. If dedicated data endpoints ARE ENABLED (which is required if (a) Public Network Access is disabled, and (b) ensuring all comms go through Private Endpoint),"
echo "   ACR will return a 307 redirect URL that **is NOT A SAS URL, but is functionally equivalent to a SAS URL in every way.**"
echo "   This dedicated data endpoint 307 redirect URL is available for downloading the layer blob and is functionally equivalent to the SAS URL for non-DDE scenario earlier."
echo "   In this scenario, the 307 redirect URL is dedicated to the registry based on its name, with the pattern <registryname>.<region>.data.azurecr.io"
echo "   The 307 redirect URL in this scenario has a similar 20 minute validity, with the advantage being the URL is known ahead of time for client-side firewall rule configurations."
echo "**********************************************************************************"

# names
SUFFIX="$(date -u +%Y%m%d%H%M%S)" # Suffix for RG and ACR name based on current time for uniqueness
BASENAME="${PREFIX}${SUFFIX}"
RG="$BASENAME"
ACR="$BASENAME"
LOGIN="${ACR}.azurecr.io"

echo "RG=$RG  ACR=$ACR  LOGIN=$LOGIN  LOC=$LOCATION  DDE=$DDE_FLAG"

# prerequisites (quick)
command -v az >/dev/null || { echo "need az cli" >&2; exit 1; }
command -v jq >/dev/null || { echo "need jq" >&2; exit 1; }
command -v curl >/dev/null || { echo "need curl" >&2; exit 1; }
az account show >/dev/null || az login

TENANT="$(az account show --query tenantId -o tsv)"

# 1) create RG + ACR
echo "**********************************************************************************"
echo "*********************** Creating Resource Group and ACR **************************"
echo "**********************************************************************************"
az group create -n "$RG" -l "$LOCATION" >/dev/null
az acr create -g "$RG" -n "$ACR" -l "$LOCATION" --sku Premium >/dev/null
if [[ "$DDE_FLAG" == "Y" ]]; then
    az acr update -g "$RG" -n "$ACR" --data-endpoint-enabled true >/dev/null
fi

# 2) Populate docker.io/library/nginx:latest from Docker Hub into library/nginx:latest in ACR
echo "**********************************************************************************"
echo "************* Populate docker.io/library/nginx:latest to registry $ACR with docker pull/push"
echo "**********************************************************************************"
docker pull "docker.io/library/nginx:latest"
docker tag "docker.io/library/nginx:latest" "$LOGIN/library/nginx:latest"
az acr login -n "$ACR" -g "$RG"
docker push "$LOGIN/library/nginx:latest"
echo "Pulled docker.io/library/nginx:latest and pushed to $LOGIN/library/nginx:latest"

# 3) Entra token (ARM audience), then exchange → ACR refresh token
echo "**********************************************************************************"
echo "**************************** Performing Entra AuthN ******************************"
echo "**********************************************************************************"
ARM_ACCESS_TOKEN="$(az account get-access-token --resource-type arm --query accessToken -o tsv)"

# 4) # Exchange Entra access token → ACR REFRESH token
echo "**********************************************************************************"
echo "***************** Performing Registry Login Server AuthN *************************"
echo "**********************************************************************************"
REFRESH_TOKEN="$(curl -sS -X POST -H "Content-Type: application/x-www-form-urlencoded" \
  -d "grant_type=access_token&service=${LOGIN}&tenant=${TENANT}&access_token=${ARM_ACCESS_TOKEN}" \
  "https://${LOGIN}/oauth2/exchange" | jq -r .refresh_token)"

# 5) Exchange REFRESH → ACCESS token (scope = repository:library/nginx:pull)
echo "**********************************************************************************"
echo "****** Performing ACR OAuth Exchange for Repo-Scoped Pull Access Token ***********"
echo "**********************************************************************************"
SCOPE="repository:library/nginx:pull"
ACCESS_TOKEN="$(curl -sS -X POST -H "Content-Type: application/x-www-form-urlencoded" \
  -d "grant_type=refresh_token&service=${LOGIN}&scope=${SCOPE}&refresh_token=${REFRESH_TOKEN}" \
  "https://${LOGIN}/oauth2/token" | jq -r .access_token)"

# 6) Get manifest JSON (handle multi-arch by picking linux/amd64 child)
echo "**********************************************************************************"
echo "************** Getting the manifest for the linux/amd64 image ********************"
echo "**********************************************************************************"
MAN_RAW="$(curl -sS -H "Authorization: Bearer ${ACCESS_TOKEN}" \
  -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
  "https://${LOGIN}/v2/library/nginx/manifests/latest")"
MEDIA="$(echo "$MAN_RAW" | jq -r '.mediaType // empty')"

# If multi-arch manifest was returned earlier, then issue GET Manifest for the linux/amd64 image.
if [[ "$MEDIA" == *"manifest.list.v2+json"* || "$MEDIA" == *"image.index.v1+json"* ]]; then
  LINUX_AMD64_DIGEST="$(echo "$MAN_RAW" | jq -r '.manifests[] | select(.platform.os=="linux" and .platform.architecture=="amd64") | .digest' | head -n1)"
  MANIFEST="$(curl -sS -H "Authorization: Bearer ${ACCESS_TOKEN}" \
    -H "Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
    "https://${LOGIN}/v2/library/nginx/manifests/${LINUX_AMD64_DIGEST}")"
else
  MANIFEST="$MAN_RAW"
fi
echo "**********************************************************************************"
echo "************** Printing image manifest for linux/amd64 image *********************"
echo "**********************************************************************************"
echo "$MANIFEST" | jq
echo "**********************************************************************************"
echo "************** End of image manifest for linux/amd64 image ***********************"
echo "**********************************************************************************"

# 7) First layer digest
LAYER_DIGEST="$(echo "$MANIFEST" | jq -r '.layers[0].digest')"
echo "first layer digest: $LAYER_DIGEST"
LAYER_DIGEST_ESC="$(printf '%s' "$LAYER_DIGEST" | sed 's/:/%3A/g')"
echo "first layer digest (URL escaped): $LAYER_DIGEST_ESC"

# 8) Show the 307 redirect Location for GetBlob
echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
echo "!!!!!!!!!!!!!!!!!!!!!! Issuing GetBlob for first layer blob !!!!!!!!!!!!!!!!!!!!!!"
echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
REDIRECT_RESPONSE=$(curl -i -sS -H "Authorization: Bearer ${ACCESS_TOKEN}" \
  "https://${LOGIN}/v2/library/nginx/blobs/${LAYER_DIGEST_ESC}")
echo "**********************************************************************************"
echo "*********** Printing redirect response with headers for GetBlob ******************"
echo "**********************************************************************************"
echo "$REDIRECT_RESPONSE"
echo "**********************************************************************************"
echo "*********** End of redirect response with headers for GetBlob ********************"
echo "**********************************************************************************"

REDIRECT_URL="$(echo "$REDIRECT_RESPONSE" | grep -i '^Location:' | sed -E 's/^Location:\s*//I' | tr -d '\r' | tail -n1)"
echo "307 Location URL WITH 20 MINUTE VALIDITY (confirmed by ACR engineering) → $REDIRECT_URL"
echo "**********************************************************************************"

# 9) Download via redirected URL (no ACR auth needed)
curl -o /tmp/layer1_saved_by_script.bin "$REDIRECT_URL" 
echo "saved /tmp/layer1_saved_by_script.bin ($(/usr/bin/stat -f%z /tmp/layer1_saved_by_script.bin 2>/dev/null || stat -c%s /tmp/layer1_saved_by_script.bin) bytes)"

echo "Done. RG=$RG  ACR=$ACR  LOGIN=$LOGIN  LOC=$LOCATION  PE=$DDE_FLAG"

echo "**********************************************************************************"
echo "* To manually download, feel free to run 'curl -o \"/tmp/layer1_saved_by_manual_command_run.bin\" \"$REDIRECT_URL\"'"
echo "**********************************************************************************"
echo "* Also feel free to run 'stat -c%s \"/tmp/layer1_saved_by_manual_command_run.bin\"' to measure the size of the downloaded layer to validate that it matches the layer size in the manifest JSON"
echo "**********************************************************************************"
