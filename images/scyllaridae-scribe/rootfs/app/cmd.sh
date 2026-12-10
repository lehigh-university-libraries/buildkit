#!/usr/bin/env bash

set -eou pipefail

SOURCE_EXT="${1,,}"
case "$SOURCE_EXT" in
  jpg|jpeg|png|tif|tiff|jp2|webp|gif) ;;
  *) printf 'Unsupported image extension: %s\n' "$SOURCE_EXT" >&2; exit 1 ;;
esac

: "${SCRIBE_API_URL:?SCRIBE_API_URL is required}"
if [[ -n "${SCRIBE_API_JWT_FILE:-}" ]]; then
  SCRIBE_CREDENTIAL=$(cat "$SCRIBE_API_JWT_FILE")
  SCRIBE_AUTH_HEADER=Authorization
  SCRIBE_CREDENTIAL="Bearer $SCRIBE_CREDENTIAL"
else
  : "${SCRIBE_API_TOKEN:?SCRIBE_API_TOKEN or SCRIBE_API_JWT_FILE is required}"
  SCRIBE_AUTH_HEADER=X-Scribe-API-Key
  SCRIBE_CREDENTIAL=$SCRIBE_API_TOKEN
fi
: "${SCRIBE_WORKSPACE_ID:?SCRIBE_WORKSPACE_ID is required}"
if [[ ! "$SCRIBE_WORKSPACE_ID" =~ ^[1-9][0-9]*$ ]]; then
  printf 'SCRIBE_WORKSPACE_ID must be a positive integer.\n' >&2
  exit 1
fi

# Drupal supplies the operation ID, source media UUID, context and node ID.
OPERATION_ID=${2:-}
EXTERNAL_REFERENCE_ID=${3:-}
CONTEXT_ID=${4:-0}
NODE_ID=${5:-}
ENCODED_METADATA=${6:-}
MODE=${7:-ingest}
if [[ "$MODE" == reprocess && "$CONTEXT_ID" == r* ]]; then
  CONTEXT_ID=${CONTEXT_ID#r}
elif [[ "$MODE" == reprocess ]]; then
  printf 'Invalid Scribe reprocess marker.\n' >&2
  exit 1
fi
if [[ "$MODE" != ingest && "$MODE" != reprocess ]]; then
  printf 'Invalid Scribe operation mode.\n' >&2
  exit 1
fi
if [[ ! "$NODE_ID" =~ ^[1-9][0-9]{0,18}$ ]]; then
  printf 'Scribe requires a positive Islandora node ID.\n' >&2
  exit 1
fi
if [[ ! "$CONTEXT_ID" =~ ^(0|[1-9][0-9]{0,18})$ ]]; then
  printf 'Scribe context ID must be a nonnegative integer.\n' >&2
  exit 1
fi
if [[ ! "$OPERATION_ID" =~ ^[a-f0-9]{32}$ || ! "$EXTERNAL_REFERENCE_ID" =~ ^[a-f0-9-]{36}$ ]]; then
  printf 'Scribe requires an Islandora operation ID and source UUID.\n' >&2
  exit 1
fi
: "${ISLANDORA_SCRIBE_CORRELATION_URL:?Public HTTPS correlation endpoint is required}"
: "${ISLANDORA_SCRIBE_CORRELATION_SECRET:?Separate correlation signing secret is required}"
if [[ ! "$ISLANDORA_SCRIBE_CORRELATION_URL" =~ ^https://[^/?#@]+/islandora-scribe/correlation$ ]] || (( ${#ISLANDORA_SCRIBE_CORRELATION_SECRET} < 32 || ${#ISLANDORA_SCRIBE_CORRELATION_SECRET} > 1024 )); then
  printf 'Invalid correlation endpoint or signing secret.\n' >&2
  exit 1
fi
umask 077
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

jq -n --arg node "$NODE_ID" '{external_identifier:$node}' > "$TMP_DIR/metadata.json"
if [[ -n "$ENCODED_METADATA" ]]; then
  if (( ${#ENCODED_METADATA} > 16384 )) || [[ ! "$ENCODED_METADATA" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] ||
    ! printf '%s' "$ENCODED_METADATA" | base64 -d > "$TMP_DIR/metadata.json" ||
    ! jq -e --arg node "$NODE_ID" 'type == "object" and .external_identifier == $node and (.title | type == "string") and all(to_entries[]; (.key == "external_identifier" or .key == "title" or .key == "catalog.genre" or .key == "catalog.language" or .key == "catalog.model" or .key == "catalog.resource_type") and (.value | type == "string" and length <= 4096))' "$TMP_DIR/metadata.json" > /dev/null; then
    printf 'Invalid Scribe source metadata.\n' >&2
    exit 1
  fi
fi

INPUT="$TMP_DIR/image.$SOURCE_EXT"
cat > "$INPUT"
SIZE=$(wc -c < "$INPUT" | tr -d ' ')
if (( SIZE == 0 || SIZE > 104857600 )); then
  printf 'Image must be between 1 byte and 100 MiB.\n' >&2
  exit 1
fi

# Scribe cannot decode JPEG-compressed, tiled or BigTIFF pyramids, or every
# JPEG 2000 variant, so send the full-resolution level as a JPEG instead.
case "$SOURCE_EXT" in
  tif|tiff|jp2)
    if ! vips copy "${INPUT}[page=0]" "$TMP_DIR/image.jpg[Q=90]" 2>/dev/null; then
      printf 'Unable to convert %s image to JPEG.\n' "$SOURCE_EXT" >&2
      exit 1
    fi
    INPUT="$TMP_DIR/image.jpg"
    SOURCE_EXT=jpg
    SIZE=$(wc -c < "$INPUT" | tr -d ' ')
    if (( SIZE == 0 || SIZE > 104857600 )); then
      printf 'Converted image must be between 1 byte and 100 MiB.\n' >&2
      exit 1
    fi
    ;;
esac

DIGEST=$(sha256sum "$INPUT" | cut -d ' ' -f 1)
FILENAME="image-${DIGEST:0:16}.$SOURCE_EXT"
BATCH_ID=$OPERATION_ID
BASE_URL=${SCRIBE_API_URL%/}

rpc() {
  local method=$1 request=$2 response=$3 status
  if [[ -n "${SCRIBE_API_JWT_FILE:-}" ]]; then
    SCRIBE_CREDENTIAL="Bearer $(cat "$SCRIBE_API_JWT_FILE")"
  fi
jq -nr \
  --arg token "$SCRIBE_CREDENTIAL" \
  --arg auth_header "$SCRIBE_AUTH_HEADER" \
  --arg workspace "$SCRIBE_WORKSPACE_ID" \
  '"header = " + (($auth_header + ": " + $token) | @json), "header = " + (("X-Scribe-Workspace-ID: " + $workspace) | @json)' \
  > "$TMP_DIR/curl.conf"

  if ! status=$(curl --silent --show-error --output "$response" --write-out '%{http_code}' \
    --connect-timeout 10 --max-time 900 \
    --request POST "$BASE_URL/scribe.v1.$method" \
    --header 'Content-Type: application/json' \
    --header 'Connect-Protocol-Version: 1' \
    --config "$TMP_DIR/curl.conf" \
    --data-binary "@$request"); then
    printf 'Scribe request failed: %s\n' "$method" >&2
    return 1
  fi
  if [[ ! "$status" =~ ^2 ]]; then
    printf 'Scribe request failed: %s returned HTTP %s\n' "$method" "$status" >&2
    return 1
  fi
}

if [[ "$MODE" == reprocess ]]; then
  callback() {
    local phase=$1 extra=$2 output=$3 timestamp signature status
    jq -cn --slurpfile extra "$extra" --arg phase "$phase" --arg operation "$OPERATION_ID" \
      --arg external "$EXTERNAL_REFERENCE_ID" --argjson workspace "$SCRIBE_WORKSPACE_ID" \
      --argjson node "$NODE_ID" --argjson context "$CONTEXT_ID" \
      '$extra[0] + {phase:$phase,operationId:$operation,externalReferenceId:$external,workspaceId:$workspace,nodeId:$node,contextId:$context}' > "$TMP_DIR/callback.json"
    timestamp=$(date +%s)
    signature=$({ printf '%s.' "$timestamp"; cat "$TMP_DIR/callback.json"; } | openssl dgst -sha256 -hmac "$ISLANDORA_SCRIBE_CORRELATION_SECRET" -r | cut -d ' ' -f 1)
    if ! status=$(curl --silent --show-error --output "$output" --write-out '%{http_code}' \
      --connect-timeout 10 --max-time 180 --request POST "$ISLANDORA_SCRIBE_CORRELATION_URL" \
      --header 'Content-Type: application/json' --header "X-Scribe-Timestamp: $timestamp" \
      --header "X-Scribe-Signature: v1=$signature" --data-binary "@$TMP_DIR/callback.json") || [[ ! "$status" =~ ^2 ]]; then
      printf 'Islandora reprocess callback failed.\n' >&2
      return 1
    fi
  }

  printf '{}' > "$TMP_DIR/extra.json"
  callback plan "$TMP_DIR/extra.json" "$TMP_DIR/plan.json"
  ITEM_ID=$(jq -er '.itemId | select(type == "string" and length > 0)' "$TMP_DIR/plan.json")
  ITEM_IMAGE_ID=$(jq -er '.itemImageId | select(type == "number" and . > 0 and . <= 9007199254740991) | tostring' "$TMP_DIR/plan.json")
  if jq -e '.complete == true' "$TMP_DIR/plan.json" > /dev/null; then
    printf '<html></html>'
    exit 0
  fi
  jq -n --arg id "$ITEM_ID" '{itemId:$id}' > "$TMP_DIR/request.json"
  rpc ItemService/GetItem "$TMP_DIR/request.json" "$TMP_DIR/item.json"
  jq -e --arg item "$ITEM_ID" --arg image "$ITEM_IMAGE_ID" --arg external "$EXTERNAL_REFERENCE_ID" \
    '.item.id == $item and .item.externalReferenceId == $external and any(.item.images[]; (.id | tostring) == $image)' "$TMP_DIR/item.json" > /dev/null
  REVISION=$(jq -er '.expectedRevision | tostring' "$TMP_DIR/plan.json")
  RESOLVED_CONTEXT=$(jq -er '.resolvedContextId | tostring' "$TMP_DIR/plan.json")
  if [[ "$REVISION" == 0 ]]; then
    RESOLVED_CONTEXT=$CONTEXT_ID
    jq -n --arg image "$ITEM_IMAGE_ID" '{itemImageId:$image}' > "$TMP_DIR/request.json"
    rpc AnnotationService/GetAnnotationPage "$TMP_DIR/request.json" "$TMP_DIR/page.json"
    REVISION=$(jq -er '.revision | tonumber | select(. > 0 and . <= 9007199254740991)' "$TMP_DIR/page.json")
    jq -n --argjson revision "$REVISION" --argjson context "$RESOLVED_CONTEXT" '{revision:$revision,resolvedContextId:$context}' > "$TMP_DIR/extra.json"
    callback prepare "$TMP_DIR/extra.json" "$TMP_DIR/prepared.json"
    REVISION=$(jq -er '.expectedRevision | tostring' "$TMP_DIR/prepared.json")
    RESOLVED_CONTEXT=$(jq -er '.resolvedContextId | tostring' "$TMP_DIR/prepared.json")
  fi
  jq -n --arg image "$ITEM_IMAGE_ID" --arg revision "$REVISION" --arg context "$RESOLVED_CONTEXT" --slurpfile metadata "$TMP_DIR/metadata.json" \
    '{itemImageId:$image,expectedRevision:$revision,contextId:$context,skipIfSameContext:true,metadataJson:($metadata[0]|tojson)}' > "$TMP_DIR/request.json"
  rpc ImageProcessingService/ReprocessItemImage "$TMP_DIR/request.json" "$TMP_DIR/reprocessed.json"
  jq -e --arg image "$ITEM_IMAGE_ID" --arg context "$RESOLVED_CONTEXT" '(.itemImageId | tostring) == $image and (($context == "0") or ((.contextId | tostring) == $context))' "$TMP_DIR/reprocessed.json" > /dev/null
  if jq -e '.unchanged == true' "$TMP_DIR/reprocessed.json" > /dev/null; then
    printf '{"noop":true}' > "$TMP_DIR/extra.json"
    callback finish "$TMP_DIR/extra.json" "$TMP_DIR/finished.json"
    printf '<html></html>'
    exit 0
  fi
  JOB_ID=$(jq -er '.transcriptionJobId | tostring | select(test("^[1-9][0-9]*$"))' "$TMP_DIR/reprocessed.json")
  for ((attempt = 0; attempt < 1800; attempt++)); do
    jq -n --arg job_id "$JOB_ID" '{jobId:$job_id}' > "$TMP_DIR/request.json"
    rpc TranscriptionService/GetTranscriptionJob "$TMP_DIR/request.json" "$TMP_DIR/job.json"
    JOB_STATUS=$(jq -er '.job.status' "$TMP_DIR/job.json")
    case "$JOB_STATUS" in
      TRANSCRIPTION_JOB_STATUS_COMPLETED|3) break ;;
      TRANSCRIPTION_JOB_STATUS_FAILED|TRANSCRIPTION_JOB_STATUS_CANCELED|TRANSCRIPTION_JOB_STATUS_SUPERSEDED|4|5|6) exit 1 ;;
    esac
    sleep 2
  done
  if (( attempt == 1800 )); then printf 'Scribe transcription timed out.\n' >&2; exit 1; fi
  printf '{"noop":false}' > "$TMP_DIR/extra.json"
  callback finish "$TMP_DIR/extra.json" "$TMP_DIR/finished.json"
  printf '<html></html>'
  exit 0
fi

jq -n \
  --arg batch_id "$BATCH_ID" \
  --arg filename "$FILENAME" \
  --arg node "$NODE_ID" \
  --arg external_reference_id "$EXTERNAL_REFERENCE_ID" \
  --arg context_id "$CONTEXT_ID" \
  --arg size "$SIZE" \
  --arg digest "$DIGEST" \
  --slurpfile metadata "$TMP_DIR/metadata.json" \
  '{batchId:$batch_id,name:$node,metadata:($metadata[0]|tojson),externalReferenceId:$external_reference_id,files:[{filename:$filename,size:$size,contentSha256:$digest}]} | if $context_id == "0" then . else . + {contextId:$context_id} end' \
  > "$TMP_DIR/start-batch.json"
rpc ItemService/StartUploadBatch "$TMP_DIR/start-batch.json" "$TMP_DIR/start-batch-response.json"

base64 "$INPUT" | tr -d '\n' > "$TMP_DIR/image.base64"
jq -n \
  --arg batch_id "$BATCH_ID" \
  --rawfile image_data "$TMP_DIR/image.base64" \
  '{batchId:$batch_id,sequence:1,imageData:$image_data}' \
  > "$TMP_DIR/upload-image.json"
rpc ItemService/UploadItemImage "$TMP_DIR/upload-image.json" "$TMP_DIR/upload-image-response.json"

JOB_ID=$(jq -er '.transcriptionJobId | select(. != "0" and . != 0)' "$TMP_DIR/upload-image-response.json")
for ((attempt = 0; attempt < 1800; attempt++)); do
  jq -n --arg job_id "$JOB_ID" '{jobId:$job_id}' > "$TMP_DIR/get-job.json"
  rpc TranscriptionService/GetTranscriptionJob "$TMP_DIR/get-job.json" "$TMP_DIR/job.json"
  JOB_STATUS=$(jq -er '.job.status' "$TMP_DIR/job.json")
  case "$JOB_STATUS" in
    TRANSCRIPTION_JOB_STATUS_COMPLETED|3) break ;;
    TRANSCRIPTION_JOB_STATUS_FAILED|TRANSCRIPTION_JOB_STATUS_CANCELED|TRANSCRIPTION_JOB_STATUS_SUPERSEDED|4|5|6)
      printf 'Scribe transcription ended with status %s.\n' "$JOB_STATUS" >&2
      exit 1
      ;;
  esac
  sleep 2
done
if (( attempt == 1800 )); then
  printf 'Scribe transcription timed out.\n' >&2
  exit 1
fi

ITEM_IMAGE_ID=$(jq -er '.image.id' "$TMP_DIR/upload-image-response.json")
jq -n --arg item_image_id "$ITEM_IMAGE_ID" '{itemImageId:$item_image_id}' \
  > "$TMP_DIR/get-page.json"
rpc AnnotationService/GetAnnotationPage "$TMP_DIR/get-page.json" "$TMP_DIR/page.json"
REVISION=$(jq -er '.revision' "$TMP_DIR/page.json")
jq -n \
  --arg item_image_id "$ITEM_IMAGE_ID" \
  --arg revision "$REVISION" \
  '{itemImageId:$item_image_id,expectedRevision:$revision,format:"ANNOTATION_EXPORT_FORMAT_HOCR"}' \
  > "$TMP_DIR/export-hocr.json"
rpc AnnotationService/ExportAnnotationPage "$TMP_DIR/export-hocr.json" "$TMP_DIR/hocr.json"
ITEM_ID=$(jq -er '.item.id' "$TMP_DIR/start-batch-response.json")
jq -cn --arg operation "$OPERATION_ID" --arg external "$EXTERNAL_REFERENCE_ID" \
  --arg item "$ITEM_ID" --arg context "$CONTEXT_ID" --argjson image "$ITEM_IMAGE_ID" --argjson workspace "$SCRIBE_WORKSPACE_ID" \
  '{operationId:$operation,externalReferenceId:$external,itemId:$item,itemImageId:$image,workspaceId:$workspace,contextId:$context}' \
  > "$TMP_DIR/correlation.json"
TIMESTAMP=$(date +%s)
SIGNATURE=$({ printf '%s.' "$TIMESTAMP"; cat "$TMP_DIR/correlation.json"; } | openssl dgst -sha256 -hmac "$ISLANDORA_SCRIBE_CORRELATION_SECRET" -r | cut -d ' ' -f 1)
if ! STATUS=$(curl --silent --show-error --output "$TMP_DIR/callback-response" --write-out '%{http_code}' \
  --connect-timeout 10 --max-time 30 --request POST "$ISLANDORA_SCRIBE_CORRELATION_URL" \
  --header 'Content-Type: application/json' --header "X-Scribe-Timestamp: $TIMESTAMP" \
  --header "X-Scribe-Signature: v1=$SIGNATURE" --data-binary "@$TMP_DIR/correlation.json") || [[ ! "$STATUS" =~ ^2 ]]; then
  printf 'Islandora correlation callback failed.\n' >&2
  exit 1
fi
jq -erj '.content | select(length > 0) | @base64d' "$TMP_DIR/hocr.json"
