#!/usr/bin/env bash
set -euo pipefail

# The input is one PDF. Scribe's durable upload batch provides ordered pages
# and idempotent retries; the caller's canonical node is its stable identity.
node=${1:-}
source=${2:-}
metadata=${3:-}
: "${SCRIBE_API_URL:?SCRIBE_API_URL is required}"
: "${SCRIBE_API_TOKEN:?SCRIBE_API_TOKEN is required}"
: "${SCRIBE_WORKSPACE_ID:?SCRIBE_WORKSPACE_ID is required}"
: "${MERGEPDF_ASSEMBLY_URL:?MERGEPDF_ASSEMBLY_URL is required}"
if [[ ! "$node" =~ ^https://[^/?#@]+/node/[1-9][0-9]*$ || ! "$source" =~ ^[a-f0-9-]{36}$ || ! "$SCRIBE_API_URL" =~ ^https://[^/?#@]+/?$ || ( ! "$MERGEPDF_ASSEMBLY_URL" =~ ^https://[^/?#@]+/[^?#]*$ && "$MERGEPDF_ASSEMBLY_URL" != 'http://islandora-mergepdf-assemble:8080/' ) || ! "$SCRIBE_WORKSPACE_ID" =~ ^[1-9][0-9]*$ ]]; then
  printf 'Invalid PDF processing configuration.\n' >&2
  exit 1
fi
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [[ -n "$metadata" ]]; then
  if (( ${#metadata} > 16384 )) || [[ ! "$metadata" =~ ^[A-Za-z0-9_-]+={0,2}$ ]] ||
    ! printf '%s' "$metadata" | tr '_-' '/+' | base64 -d > "$work/metadata.json" ||
    ! jq -e --arg node "${node##*/}" 'type == "object" and .external_identifier == $node and all(to_entries[]; (.key == "external_identifier" or .key == "title" or .key == "catalog.genre" or .key == "catalog.language" or .key == "catalog.model" or .key == "catalog.resource_type") and (.value | type == "string" and length <= 4096))' "$work/metadata.json" >/dev/null; then
    printf 'Invalid source metadata.\n' >&2
    exit 1
  fi
else
  jq -n --arg node "${node##*/}" '{external_identifier:$node}' > "$work/metadata.json"
fi
head -c 1073741825 > "$work/source.pdf"
if (( $(wc -c < "$work/source.pdf") > 1073741824 )); then
  printf 'PDF exceeds the input size limit.\n' >&2
  exit 1
fi
if [[ $(head -c 5 "$work/source.pdf") != '%PDF-' ]]; then
  printf 'Invalid PDF input.\n' >&2
  exit 1
fi
pages=$(pdfinfo "$work/source.pdf" | awk '/^Pages:/ {print $2}')
if [[ ! "$pages" =~ ^[1-9][0-9]*$ ]] || (( pages > 1000 )); then
  printf 'PDF must contain between 1 and 1000 pages.\n' >&2
  exit 1
fi
batch=$(printf '%s\n%s' "$SCRIBE_WORKSPACE_ID" "$node" | sha256sum | cut -d ' ' -f 1)
jq -nr --arg token "$SCRIBE_API_TOKEN" --arg workspace "$SCRIBE_WORKSPACE_ID" \
  '["X-Scribe-API-Key: " + $token, "X-Scribe-Workspace-ID: " + $workspace, "Content-Type: application/json", "Connect-Protocol-Version: 1"][] | "header = " + (. | @json)' > "$work/scribe.conf"
rpc() {
  local method=$1 request=$2 output=$3 status attempt
  for attempt in 1 2 3 4 5; do
    status=$(curl -sS --max-redirs 0 --connect-timeout 30 --max-time 900 --output "$output" --write-out '%{http_code}' \
      --config "$work/scribe.conf" --data-binary "@$request" "${SCRIBE_API_URL%/}/scribe.v1.$method") || status=000
    RPC_STATUS=$status
    if [[ "$status" =~ ^2 ]]; then return 0; fi
    if [[ "$status" != 000 && "$status" != 429 && ! "$status" =~ ^5 && ( "$method" != ItemService/UploadItemImage || "$status" != 409 ) ]]; then break; fi
    if (( attempt < 5 )); then sleep "$((1 << (attempt - 1)))"; fi
  done
  if [[ "$method" != ItemService/StartUploadBatch || "$status" != 409 ]]; then
    printf 'Scribe request %s failed (HTTP %s).\n' "$method" "$status" >&2
  fi
  return 1
}

# Render one page at a time. The declared batch binds every page's digest and
# size, so a changed source cannot silently replace an existing Scribe item.
: > "$work/files.jsonl"
total=0
for ((page=1; page<=pages; page++)); do
  index=$((page-1))
  dimensions=$(pdfinfo -f "$page" -l "$page" "$work/source.pdf" | awk '/^Page[[:space:]]+[0-9]+ size:/ {w=$4*300/72; h=$6*300/72; if (w>0 && h>0 && w<=30000 && h<=30000 && w*h<=100000000) print "ok"}')
  if [[ "$dimensions" != ok ]]; then
    printf 'PDF page exceeds image dimension limits.\n' >&2
    exit 1
  fi
  pdftoppm -f "$page" -l "$page" -r 300 -jpeg -singlefile "$work/source.pdf" "$work/img_$index" >/dev/null 2>&1
  image="$work/img_$index.jpg"
  size=$(wc -c < "$image")
  if (( size < 1 || size > 104857600 || total + size > 2147483648 )); then
    printf 'Rendered PDF exceeds the Scribe upload limit.\n' >&2
    exit 1
  fi
  total=$((total + size))
  digest=$(sha256sum "$image" | cut -d ' ' -f 1)
  jq -cn --arg filename "img_$index.jpg" --arg size "$size" --arg digest "$digest" \
    '{filename:$filename,size:$size,contentSha256:$digest}' >> "$work/files.jsonl"
done
# Only existing batches pass Scribe's workspace ownership check. Start is
# idempotent, including when a previous response was lost.
jq -n --arg batch "$batch" --arg node "$node" --arg source "$source" --slurpfile metadata "$work/metadata.json" \
    '{batchId:$batch,name:($metadata[0].title // $node),metadata:($metadata[0]|tojson),externalReferenceId:$source,files:[inputs]}' "$work/files.jsonl" > "$work/request.json"
if ! rpc ItemService/StartUploadBatch "$work/request.json" "$work/start.json"; then
  # A catalog edit changes the request hash. Resume only if the source
  # and ordered page digests still match the existing batch.
  if [[ "${RPC_STATUS:-}" != 409 ]]; then exit 1; fi
  jq -n --arg batch "$batch" '{batchId:$batch}' > "$work/request.json"
  rpc ItemService/GetUploadBatch "$work/request.json" "$work/start.json"
  jq -se --slurpfile existing "$work/start.json" --arg source "$source" \
    '($existing[0].item.externalReferenceId == $source) and (map({filename, size:(.size|tostring), contentSha256}) == [$existing[0].batch.files[] | {filename, size:(.size|tostring), contentSha256}])' "$work/files.jsonl" >/dev/null || {
      printf 'The PDF source changed; refusing to replace an existing Scribe item.\n' >&2
      exit 1
    }
fi
item=$(jq -er '.item.id | select(type == "string" and length > 0)' "$work/start.json")
: > "$work/jobs.jsonl"
for ((page=1; page<=pages; page++)); do
  index=$((page-1))
  base64 "$work/img_$index.jpg" | tr -d '\n' > "$work/image.base64"
  jq -n --arg batch "$batch" --argjson sequence "$page" --rawfile data "$work/image.base64" \
    '{batchId:$batch,sequence:$sequence,imageData:$data}' > "$work/request.json"
  rpc ItemService/UploadItemImage "$work/request.json" "$work/upload.json"
  jq -ce '{imageId:(.image.id|tostring),jobId:(.transcriptionJobId|tostring)} | select(.imageId != "0" and .jobId != "0")' "$work/upload.json" >> "$work/jobs.jsonl"
done
page=0
failed_pages=0
while IFS= read -r record; do
  page=$((page+1))
  image=$(jq -er '.imageId | select(test("^[1-9][0-9]*$"))' <<< "$record")
  job=$(jq -r .jobId <<< "$record")
  for ((attempt=0; attempt<7200; attempt++)); do
    jq -n --arg id "$job" '{jobId:$id}' > "$work/request.json"
    rpc TranscriptionService/GetTranscriptionJob "$work/request.json" "$work/job.json"
    status=$(jq -r '.job.status' "$work/job.json")
    case "$status" in
      TRANSCRIPTION_JOB_STATUS_COMPLETED|3) break ;;
      TRANSCRIPTION_JOB_STATUS_FAILED|TRANSCRIPTION_JOB_STATUS_CANCELED|TRANSCRIPTION_JOB_STATUS_SUPERSEDED|4|5|6)
        # Upload retries return the original job ID. A retry in the editor
        # creates a separate job for this same image, listed newest first.
        jq -n --arg image "$image" '{itemImageId:$image,pageSize:1}' > "$work/request.json"
        rpc TranscriptionService/ListTranscriptionJobs "$work/request.json" "$work/latest.json"
        latest=$(jq -er --arg image "$image" --arg job "$job" '
          .jobs[0] | select(.itemImageId == $image) | .id
          | select(test("^[1-9][0-9]*$"))
          | select([length, .] >= [($job | length), $job])' "$work/latest.json")
        if [[ "$latest" != "$job" ]]; then
          job=$latest
          continue
        fi
        jq -r --arg page "$page" --arg image "$image" --arg job "$job" \
          '.job | "Page transcription failed: page=\($page) image=\($image) job=\($job) context=\(.contextId // 0) status=\(.status) reason=\((.errorMessage // "unavailable")[0:256] | @json)"' "$work/job.json" >&2
        if [[ "$status" == TRANSCRIPTION_JOB_STATUS_FAILED || "$status" == 4 ]]; then
          # Preserve the image and its position without inventing OCR.
          printf '<html><body><div class="ocr_page"></div></body></html>\n' > "$work/img_$((page-1)).hocr"
          failed_pages=$((failed_pages+1))
          break
        fi
        exit 1 ;;
    esac
    sleep 2
  done
  if (( attempt == 7200 )); then printf 'Page transcription timed out.\n' >&2; exit 1; fi
done < "$work/jobs.jsonl"
if (( failed_pages == pages )); then
  printf 'No page completed transcription; refusing to replace the original PDF.\n' >&2
  exit 1
fi
jq -n --arg item "$item" '{itemId:$item}' > "$work/request.json"
rpc ItemService/GetItem "$work/request.json" "$work/item.json"
jq -e --argjson pages "$pages" '(.item.images | length) == $pages' "$work/item.json" >/dev/null
index=0
while IFS= read -r record; do
  image=$(jq -r .imageId <<< "$record")
  if [[ -f "$work/img_$index.hocr" ]]; then
    index=$((index+1))
    continue
  fi
  revision=$(jq -er --arg image "$image" '[.annotationRevisions[] | select((.itemImageId|tostring) == $image) | .revision | tostring | select(test("^[1-9][0-9]*$"))] | if length == 1 then .[0] else error("missing revision") end' "$work/item.json")
  jq -n --arg id "$image" --arg revision "$revision" \
    '{itemImageId:$id,expectedRevision:$revision,format:"ANNOTATION_EXPORT_FORMAT_HOCR"}' > "$work/request.json"
  rpc AnnotationService/ExportAnnotationPage "$work/request.json" "$work/hocr.json"
  jq -erj '.content | select(length > 0) | @base64d' "$work/hocr.json" > "$work/img_$index.hocr"
  index=$((index+1))
done < "$work/jobs.jsonl"
(( index == pages ))

# Tar writes each file directly to the request, without holding a book in RAM.
printf 'header = "Content-Type: application/x-tar"\n' > "$work/merge.conf"
for ((index=0; index<pages; index++)); do printf 'img_%d.jpg\nimg_%d.hocr\n' "$index" "$index"; done > "$work/files.txt"
tar -C "$work" -cf "$work/pages.tar" -T "$work/files.txt"
if (( $(wc -c < "$work/pages.tar") > 2147483648 )); then
  printf 'Rendered PDF archive exceeds the assembly limit.\n' >&2
  exit 1
fi
status=$(curl -sS --max-redirs 0 --connect-timeout 30 --max-time 86400 --output "$work/result.pdf" --write-out '%{http_code}' \
  --config "$work/merge.conf" --data-binary "@$work/pages.tar" "$MERGEPDF_ASSEMBLY_URL")
if [[ ! "$status" =~ ^2 || $(head -c 5 "$work/result.pdf") != '%PDF-' ]]; then
  printf 'PDF assembly failed.\n' >&2
  exit 1
fi
cat "$work/result.pdf"
