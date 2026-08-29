"""
AWS Lambda entrypoint.

Scheduling is NOT wired up by this package -- see infra/schedule.md.
The intended EventBridge schedule for a 09:00 IST daily run is:

    cron(30 3 * * ? *)      # 03:30 UTC == 09:00 IST, every day

India does not observe daylight saving, so the UTC offset is fixed at +05:30
and this expression does not need seasonal adjustment.

Environment variables
---------------------
  IFSCA_SECTIONS          comma-separated section keys (default: all)
  IFSCA_S3_BUCKET         bucket for PDF storage
  IFSCA_S3_PREFIX         key prefix (default regulatory-sources/ifsca)
  IFSCA_DELAY_SECONDS     politeness delay (default 1.0)
  IFSCA_WRITE_DB          "true" to upsert into source_documents
  IFSCA_DOWNLOAD_PDFS     "false" to skip PDFs
  DATABASE_URL or PGHOST/PGPORT/PGDATABASE/PGUSER/PGPASSWORD
"""

from __future__ import annotations

import json
import logging
import os

from mavrok_scrapers.sources.ifsca import IfscaScraper, ScrapeConfig, all_section_keys

logging.getLogger().setLevel(logging.INFO)
log = logging.getLogger("ifsca_lambda")


def _flag(name: str, default: bool) -> bool:
    raw = os.environ.get(name)
    if raw is None:
        return default
    return raw.strip().lower() in ("1", "true", "yes", "on")


def handler(event, context):  # noqa: ANN001 - Lambda signature
    sections_env = os.environ.get("IFSCA_SECTIONS", "").strip()
    sections = [s.strip() for s in sections_env.split(",") if s.strip()] or all_section_keys()

    config = ScrapeConfig(
        sections=sections,
        delay_seconds=float(os.environ.get("IFSCA_DELAY_SECONDS", "1.0")),
        download_pdfs=_flag("IFSCA_DOWNLOAD_PDFS", True),
        extract_text=_flag("IFSCA_EXTRACT_TEXT", True),
        tag_issuing_authority=_flag("IFSCA_TAG_AUTHORITY", True),
        s3_bucket=os.environ.get("IFSCA_S3_BUCKET") or None,
        s3_prefix=os.environ.get("IFSCA_S3_PREFIX", "regulatory-sources/ifsca"),
    )

    result = IfscaScraper(config).run()
    summary = {
        "documents": len(result.documents),
        "section_counts": result.section_counts,
        "site_totals": result.site_totals,
        "warnings": result.warnings[:50],
        "errors": result.errors,
        "db": None,
    }

    if _flag("IFSCA_WRITE_DB", False):
        from mavrok_scrapers.sources.ifsca.repository import (
            SourceDocumentRepository, connect_from_env,
        )
        conn = connect_from_env()
        try:
            summary["db"] = SourceDocumentRepository(conn).upsert_many(result.documents)
        finally:
            conn.close()

    log.info("ifsca run summary: %s", json.dumps(summary, default=str))

    if result.errors:
        # Non-zero outcome so EventBridge/CloudWatch alarms can fire on it.
        raise RuntimeError(f"IFSCA scrape completed with errors: {result.errors}")
    return summary
