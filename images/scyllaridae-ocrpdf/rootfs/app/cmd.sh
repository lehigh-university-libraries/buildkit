#!/usr/bin/env bash

set -eou pipefail

TMP_DIR=$(mktemp -d)

cleanup() {
  cd /app
  rm -rf "$TMP_DIR"
}

trap cleanup EXIT

cd "$TMP_DIR"

cat > input.pdf

# Match Tesseract's DPI to preserve the source PDF's page dimensions.
magick -density 300 input.pdf -background white -alpha remove -alpha off -quality 85 page-%d.jpg > /dev/null 2>&1

# add OCR to each JPEG, retaining its compression in the PDF
for i in page-*.jpg; do
  tesseract "$i" "${i%.jpg}" --dpi 300 pdf > /dev/null 2>&1
done

# put the PDF back together
pdfunite page-*.pdf output.pdf > /dev/null 2>&1

# make sure the PDF is legit
pdfinfo output.pdf > /dev/null || exit 1

# print the results to stdout
cat output.pdf
