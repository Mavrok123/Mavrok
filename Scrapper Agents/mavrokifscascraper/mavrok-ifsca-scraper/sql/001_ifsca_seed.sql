-- IFSCA regulator + circular_sources seed, against Mavrok's actual schema
-- (mavrok_compliance_schema_v4.sql), not the placeholder `regulators`
-- shape (short_name/scraping_active) this file originally assumed.
--
-- One-shot, idempotent -- safe to re-run. Matches the pattern
-- server/src/db/seed.js uses for the NSE source: circular_sources.config
-- carries {"provider":"ifsca"}, which repository.py's LOAD_SOURCE_SQL
-- looks up by.

INSERT INTO regulators (code, name, country_code, jurisdiction, website_url)
VALUES (
    'IFSCA',
    'International Financial Services Centres Authority',
    'IN',
    'India',
    'https://www.ifsca.gov.in'
)
ON CONFLICT (code) DO UPDATE
SET name        = EXCLUDED.name,
    website_url = EXCLUDED.website_url;

INSERT INTO circular_sources (regulator_id, name, source_type, base_url, config)
SELECT r.id, 'IFSCA Legal Framework', 'website',
       'https://www.ifsca.gov.in/Legal/Index/wF6kttc1JR8=',
       '{"provider":"ifsca"}'::jsonb
FROM regulators r
WHERE r.code = 'IFSCA'
  AND NOT EXISTS (SELECT 1 FROM circular_sources WHERE config->>'provider' = 'ifsca');

-- Query pattern the portal uses: newest-first within a source's own section,
-- filtered by the scraper's own document type (circular_type is too coarse --
-- most IFSCA sections collapse to 'other', see repository.py's
-- _CIRCULAR_TYPE_MAP). Not scoped to IFSCA specifically -- any source that
-- sets metadata.section benefits, and a partial index can't filter by
-- source_id via a subquery (Postgres rejects subqueries in index predicates).
CREATE INDEX IF NOT EXISTS circulars_metadata_section_idx
    ON circulars (source_id, (metadata->>'section'), issue_date DESC);

-- Surfaces PDFs whose text extraction didn't fully succeed, so someone at
-- Mavrok can decide whether to OCR them rather than an empty body reaching
-- a client silently.
CREATE INDEX IF NOT EXISTS circulars_ifsca_extraction_status_idx
    ON circulars ((metadata->>'extractionStatus'))
    WHERE metadata->>'extractionStatus' IS NOT NULL
      AND metadata->>'extractionStatus' <> 'ok';
