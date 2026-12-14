# Scyllaridae Scribe PDF

Accepts an Islandora PDF, renders its pages at 300 DPI, and uploads them as
one ordered Scribe item with automatic per-page context selection. After all
pages finish, it exports their hOCR and sends the page images and hOCR to
mergepdf; the resulting searchable PDF is returned to Islandora.

Configure `SCRIBE_API_URL`, `SCRIBE_API_TOKEN`, `SCRIBE_WORKSPACE_ID`, and
`MERGEPDF_ASSEMBLY_URL`. The Scribe key requires `items:create`, `items:write`,
`items:read`, `transcription:read`, and `annotations:read`. The mergepdf
assembly endpoint is intended for the private cluster network. Temporary page
images and the archive use local disk; allow enough ephemeral storage for the
source PDF, rendered pages, archive and resulting PDF.

Uploads reuse the same Scribe batch on retries and verify every rendered page
against the original batch. A changed source fails instead of silently
overwriting an existing Scribe item. The current Scribe upload API limits a
batch to 1,000 pages and 2 GiB of rendered images.

The command contract test uses mock services and requires no credentials.
