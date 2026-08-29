# IFSCA scraper — `mavrok-regulatory-scrapers`

Fourth regulator source for the Mavrok Strategic Advisory LLP compliance
platform, alongside SEBI, NSE and BSE. Scrapes the **Legal Framework** area of
`ifsca.gov.in` — Act, Rules, Regulations, Notification, Circular, Guidelines,
FAQs, and AML/CFT/KYC Compliance — into the shared `source_documents` staging
schema, with PDFs in S3 and extracted text alongside the metadata.

Consistent with the locked decisions on the build: **no scrape-time filtering**
(everything IFSCA publishes is captured and filtered downstream), and
**all 12 issuing authorities** are kept, not just IFSCA-issued items.

---

## How it works

The IFSCA Legal Framework pages are not static HTML tables. Each page is a
server-side DataTables grid that fetches JSON from the site's own endpoint:

```
GET /Legal/GetLegalData?<full DataTables parameter set>&EncryptedId=<section>&AIlistType=<authority>
```

The scraper calls that endpoint directly rather than parsing rendered HTML,
which makes it far less brittle than a DOM scraper — there is no markup to
break. Verified working against all 8 sections on 2026-08-27.

### Two things that will bite anyone who edits `client.py`

1. **Never send `SortCol` / `SortType` to `/Legal/GetLegalData`.** The site's
   own JavaScript declares both but leaves them `undefined`, so jQuery drops
   them from the query string. If they are sent — even as empty strings — the
   endpoint returns an HTML error page with HTTP 200 instead of JSON. This was
   found the hard way; `_legal_params()` carries the same warning.
2. **The complete DataTables parameter set is mandatory.** Omitting
   `columns[i][...]`, `order[0][...]` or `search[...]` produces the same silent
   HTML error page. `_datatables_params()` reproduces it exactly.

Because the failure mode is HTTP 200 with HTML, `client._get()` explicitly
rejects any non-JSON content type rather than letting an error page parse as
an empty result set. A partial scrape that looks like a quiet news day is the
single most dangerous outcome for this product, so it is treated as an error.

### Section tokens

Section identity travels as an `EncryptedId` — an opaque, server-encrypted
token in the URL (`/Legal/Index/wF6kttc1JR8=`). Those tokens are hardcoded in
`config.py` as a **fallback only**: every run re-reads them from the live site
nav and logs a warning if any has drifted. If IFSCA rotates its encryption key,
you get a warning, not a silent empty scrape.

### Issuing authority

The list endpoint returns `IssuingAuthorityId: 0` on every row — the authority
is simply not in the payload. The only way to know who issued a circular is to
re-query the list once per authority using the site's own filter and record
which ids come back. That is what `_tag_authorities()` does, for the Circular
section only (the only section whose page exposes the filter). Documents that
no authority pass claims are left `NULL`, never guessed.

Observed split on 2026-08-27 across 404 circulars: IFSCA 348, SEBI 39, RBI 5,
CBDT 2, remainder across the other authorities.

---

## What it captures

| Section | Entries on site (2026-08-27) | PDFs |
|---|---|---|
| Act | 15 | yes |
| Rules | 2 | yes |
| Regulations | 94 | yes |
| Notification | 70 | yes |
| Circular | 404 | yes |
| Guidelines | 9 | yes |
| FAQs | 23 | yes |
| AML, CFT and KYC Compliance | 18 | yes |
| **Total** | **635** | |
| _Informal Guidance_ | _6_ | _none_ |

Every run compares its captured count against the site's own `TotalRecord` and
raises a warning on any mismatch.

### Informal Guidance is off by default — and why

`/InformalGuidance/Index` sits on a different controller and its list rows carry
**no attachment reference at all**, only an id, a title and a date, so it can
only ever be metadata. More importantly: during testing the endpoint answered
correctly at first and then began returning an HTML error page for *byte-
identical replays of the site's own request*, including after a fresh page
load, while `/Legal/GetLegalData` kept working throughout. That pattern suggests
per-endpoint throttling or a WAF rule, **but the cause was not established** —
this is an open question, not a solved one. Rather than ship a daily job that
reports an error every morning over 6 metadata-only rows, the section is
implemented but disabled. Turn it on with
`--sections ... informal_guidance` once you have watched it behave.

---

## Install and run

```bash
pip install -r requirements.txt

# smoke test: one section, no PDFs, no AWS, no DB
python run_ifsca.py --sections circular --no-pdfs --dry-run

# full snapshot to a JSON file, still no writes anywhere
python run_ifsca.py --dry-run --out ifsca_snapshot.json

# production
python run_ifsca.py --s3-bucket mavrok-regulatory-docs --write-db
```

`python tests/run_tests.py` runs the suite (17 tests, no pytest needed, no
network — the fixtures are real rows captured from the live site).

## Scheduling — 09:00 IST daily

Not wired up; see `infra/schedule.md`. The expression is
`cron(30 3 * * ? *)` (03:30 UTC = 09:00 IST, no DST to worry about), and the
Lambda entrypoint is `lambda_handler.handler`.

## Configuration

| Env var | Default | Meaning |
|---|---|---|
| `IFSCA_SECTIONS` | all enabled | comma-separated section keys |
| `IFSCA_S3_BUCKET` | — | bucket for PDFs; omit to skip S3 |
| `IFSCA_S3_PREFIX` | `regulatory-sources/ifsca` | key prefix |
| `IFSCA_DOWNLOAD_PDFS` | `true` | fetch the PDFs at all |
| `IFSCA_EXTRACT_TEXT` | `true` | run pdfminer over each PDF |
| `IFSCA_TAG_AUTHORITY` | `true` | run the per-authority tagging passes |
| `IFSCA_DELAY_SECONDS` | `1.0` | minimum gap between requests |
| `IFSCA_WRITE_DB` | `false` | upsert into `source_documents` |
| `DATABASE_URL` *or* `PGHOST`/`PGPORT`/`PGDATABASE`/`PGUSER`/`PGPASSWORD` | — | RDS connection |

S3 layout: `s3://<bucket>/<prefix>/<section>/<legal_id>/<original_filename>.pdf`

## Change detection

Each record carries a `content_hash` over source, section, external id, title,
date, authority and the PDF's SHA-256. The upsert only writes when that hash
differs, so a re-run touches `last_seen_at` and nothing else. Re-extracting text
or moving the S3 object does **not** count as a change; a silently replaced PDF
does — IFSCA does re-issue files under the same row.

External ids are stable: `ifsca:<legal_type_id>:<legal_id>`.

---

## Integration points — read before the first production run

1. **`repository.py` targets the real schema.** It writes into
   `circulars` / `circular_versions` / `files` + `circular_files` from
   `mavrok_compliance_schema_v4.sql` — the same tables the NSE ingestion
   worker (`server/`) uses, found and confirmed directly against that DDL
   (an earlier draft of this file guessed at a `source_documents` staging
   table that doesn't exist; that guess has been replaced, not just
   annotated). `circulars.circular_type` is a fixed enum that most IFSCA
   section types don't map onto cleanly — see `_CIRCULAR_TYPE_MAP` in
   repository.py — so only Circular/Notification/Guideline sections get a
   precise type; everything else lands as `'other'` with the real IFSCA type
   preserved in `metadata.ifscaDocumentType`. `circulars.issue_date` is
   `NOT NULL`, so a row with an unparseable date is **skipped** (counted in
   `skipped_no_date`, logged, never written with a guessed date) rather than
   stored with a null issue date.
2. **`sql/001_ifsca_seed.sql`** now seeds `regulators` and `circular_sources`
   with the columns those tables actually have (`code/name/country_code/
   jurisdiction/website_url` and `config->>'provider'='ifsca'` respectively),
   matching the pattern `server/src/db/seed.js` uses for NSE.
3. **The shared core.** This still ships as a standalone module. If the other
   three scrapers (SEBI/NSE/BSE) end up sharing a base class / HTTP session /
   record type, `IfscaScraper` and `SourceDocument` are the two seams to fold
   in — the parser and client below them do not care. (The NSE half of this
   already exists in `server/`, as an Express/Node worker rather than Python —
   folding the two together would mean picking one runtime.)
4. **`robots.txt`** — `ifsca.gov.in/robots.txt` returns 404, so there is no
   published crawl policy to honour or violate. The scraper identifies itself
   in its User-Agent, holds a 1 s minimum gap between requests, and makes ~50
   requests per full run (well under what the site serves a single human
   browsing session). Confirm this is acceptable for Mavrok's risk appetite —
   a courtesy note to IFSCA before going daily would not be unreasonable.

## Known limits

- **Scanned PDFs.** Text extraction reports `extraction_status = 'empty'` with
  a note when a PDF has no text layer, rather than storing an empty body that
  would look like a contentless circular downstream (recorded in
  `circulars.metadata.extractionStatus`; not OCR'd). The SQL seed adds an
  index so those rows can be found and handled.
- **Dates** are taken verbatim from the site's `dd/MM/yyyy` display value and
  parsed day-first. Anything unparseable is **skipped at write time**, never
  guessed and never stored (see point 1 above — `circulars.issue_date` is
  `NOT NULL`). These are *publication* dates as IFSCA displays them, not the
  date printed on the document, and not a compliance deadline.
- **No deadline or obligation inference.** This scraper stages circulars and
  nothing more, consistent with the locked decision that the `obligations`
  master table is populated manually from primary sources.
- **Section-token discovery** (`client.discover_sections()`) had two bugs that
  made it silently do nothing on every run — the site renders nav links as
  absolute URLs (`href="https://ifsca.gov.in/..."`) which the original regex
  didn't match, and even a match would have crashed on `Match` object
  unpacking. Both are fixed and verified live (2026-08-27): discovery now
  correctly finds all 8 section tokens and reports zero drift against
  `config.py`'s hardcoded fallback.
