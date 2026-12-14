#!/usr/bin/env bash
set -euo pipefail
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
export TEST_DIR=$dir
script=${SCRIBE_PDF_COMMAND:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/rootfs/app/cmd.sh}
export SCRIBE_API_URL=https://scribe.example SCRIBE_API_TOKEN=test SCRIBE_WORKSPACE_ID=1
export MERGEPDF_ASSEMBLY_URL=https://merge.example/assemble
cat > "$dir/pdfinfo" <<'MOCK'
#!/usr/bin/env bash
printf 'Pages: 2\nPage    1 size: 288 x 469.68 pts\n'
MOCK
cat > "$dir/pdftoppm" <<'MOCK'
#!/usr/bin/env bash
out=${!#}
printf 'image:%s' "${out##*/}" > "$out.jpg"
MOCK
cat > "$dir/sleep" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
cat > "$dir/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
output= input= url=
while (($#)); do
  case "$1" in
    --output) output=$2; shift 2 ;;
    --data-binary) input=${2#@}; shift 2 ;;
    https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
case "$url" in
  */GetUploadBatch)
    if [[ -f "$TEST_DIR/start.json" ]]; then
      jq '{item:{id:"item-1",externalReferenceId:.externalReferenceId},batch:{files:.files}}' "$TEST_DIR/start.json" > "$output"
      printf 200
    else
      printf '{}' > "$output"
      printf 403
    fi
    exit ;;
  */StartUploadBatch)
    if [[ ! -f "$TEST_DIR/retried" ]]; then
      : > "$TEST_DIR/retried"
      printf '{}' > "$output"
      printf 503
      exit
    fi
    if [[ -f "$TEST_DIR/start.json" ]] && ! cmp -s "$input" "$TEST_DIR/start.json"; then
      printf '{}' > "$output"
      printf 409
      exit
    fi
    jq -e '(.contextId // "0") == "0" and (.files | length == 2 and .[0].filename == "img_0.jpg" and .[1].filename == "img_1.jpg")' "$input" >/dev/null
    cp "$input" "$TEST_DIR/start.json"
    printf '{"item":{"id":"item-1"}}' > "$output" ;;
  */UploadItemImage)
    seq=$(jq -r .sequence "$input")
    jq -n --arg id "$seq" '{image:{id:$id},transcriptionJobId:$id}' > "$output" ;;
  */GetTranscriptionJob) printf '{"job":{"status":"TRANSCRIPTION_JOB_STATUS_COMPLETED"}}' > "$output" ;;
  */GetItem) printf '{"item":{"images":[{"id":"1"},{"id":"2"}]},"annotationRevisions":[{"itemImageId":"1","revision":"1"},{"itemImageId":"2","revision":"1"}]}' > "$output" ;;
  */ExportAnnotationPage) printf '{"content":"PHNwYW4+aGk8L3NwYW4+"}' > "$output" ;;
  https://merge.example/assemble)
    [[ $(tar -tf "$input" | tr '\n' ' ') == 'img_0.jpg img_0.hocr img_1.jpg img_1.hocr ' ]]
    printf '%%PDF-test' > "$output" ;;
  *) exit 1 ;;
esac
printf 200
MOCK
chmod +x "$dir/pdfinfo" "$dir/pdftoppm" "$dir/sleep" "$dir/curl"
export PATH="$dir:$PATH"
metadata=$(printf '%s' '{"external_identifier":"1","title":"😀"}' | base64 | tr '+/' '-_' | tr -d '\n')
[[ "$metadata" == *-* ]]
printf '%%PDF-input' | bash "$script" https://preserve.example/node/1 12345678-1234-1234-1234-123456789abc "$metadata" > "$dir/result.pdf"
[[ $(cat "$dir/result.pdf") == '%PDF-test' ]]
jq -e '.externalReferenceId == "12345678-1234-1234-1234-123456789abc"' "$dir/start.json" >/dev/null
jq -e '(.metadata | fromjson | .title) == "😀"' "$dir/start.json" >/dev/null
cp "$dir/start.json" "$dir/first.json"
printf '%%PDF-input' | bash "$script" https://preserve.example/node/1 12345678-1234-1234-1234-123456789abc > "$dir/result.pdf"
cmp "$dir/first.json" "$dir/start.json"
if printf '%%PDF-input' | bash "$script" https://preserve.example/node/1 87654321-4321-4321-4321-cba987654321 > "$dir/invalid.pdf" 2>/dev/null; then
  printf 'Changed source was accepted.\n' >&2
  exit 1
fi
[[ ! -s "$dir/invalid.pdf" ]]
