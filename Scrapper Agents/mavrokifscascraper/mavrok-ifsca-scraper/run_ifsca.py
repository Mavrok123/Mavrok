#!/usr/bin/env python3
"""
CLI entrypoint for the IFSCA scraper.

Examples
--------
  # dry run, no AWS, no DB -- prints a summary and writes a JSON file
  python run_ifsca.py --dry-run --out ifsca_snapshot.json

  # single section, no PDFs (fast smoke test)
  python run_ifsca.py --sections circular --no-pdfs --dry-run

  # full production run
  python run_ifsca.py --s3-bucket mavrok-regulatory-docs --write-db
"""

from __future__ import annotations

import argparse
import json
import logging
import sys
import time

from mavrok_scrapers.sources.ifsca import IfscaScraper, ScrapeConfig, all_section_keys
from mavrok_scrapers.sources.ifsca.config import SECTIONS


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Scrape ifsca.gov.in Legal Framework sections")
    p.add_argument("--sections", nargs="+",
                   default=[s.key for s in SECTIONS if s.enabled],
                   choices=all_section_keys(),
                   help="sections to scrape (informal_guidance is off by "
                        "default -- see config.py)")
    p.add_argument("--page-size", type=int, default=100)
    p.add_argument("--delay", type=float, default=1.0,
                   help="minimum seconds between HTTP requests")
    p.add_argument("--no-pdfs", action="store_true", help="skip PDF download entirely")
    p.add_argument("--no-text", action="store_true", help="download PDFs but skip text extraction")
    p.add_argument("--no-authority-tagging", action="store_true")
    p.add_argument("--s3-bucket", default=None)
    p.add_argument("--s3-prefix", default="regulatory-sources/ifsca")
    p.add_argument("--write-db", action="store_true", help="upsert into source_documents")
    p.add_argument("--dry-run", action="store_true", help="never write to S3 or the DB")
    p.add_argument("--out", default=None, help="write the scraped records to a JSON file")
    p.add_argument("--log-level", default="INFO")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    logging.basicConfig(
        level=getattr(logging, args.log_level.upper(), logging.INFO),
        format="%(asctime)s %(levelname)-7s %(name)s | %(message)s",
    )
    log = logging.getLogger("run_ifsca")

    config = ScrapeConfig(
        sections=list(args.sections),
        page_size=args.page_size,
        delay_seconds=args.delay,
        tag_issuing_authority=not args.no_authority_tagging,
        download_pdfs=not args.no_pdfs,
        extract_text=not args.no_pdfs and not args.no_text,
        s3_bucket=None if args.dry_run else args.s3_bucket,
        s3_prefix=args.s3_prefix,
        dry_run=args.dry_run,
    )

    started = time.time()
    result = IfscaScraper(config).run()
    elapsed = time.time() - started

    log.info("scraped %d documents in %.1fs", len(result.documents), elapsed)
    for key, count in sorted(result.section_counts.items()):
        total = result.site_totals.get(key)
        log.info("  %-18s %4d captured%s", key, count,
                 f" / {total} on site" if total else "")
    for warning in result.warnings:
        log.warning("WARNING: %s", warning)
    for error in result.errors:
        log.error("ERROR: %s", error)

    if args.out:
        with open(args.out, "w", encoding="utf-8") as fh:
            json.dump([d.to_row() for d in result.documents], fh,
                      ensure_ascii=False, indent=2, default=str)
        log.info("wrote %s", args.out)

    if args.write_db and not args.dry_run:
        from mavrok_scrapers.sources.ifsca.repository import (
            SourceDocumentRepository, connect_from_env,
        )
        conn = connect_from_env()
        try:
            stats = SourceDocumentRepository(conn).upsert_many(result.documents)
            log.info(
                "db: %d inserted, %d updated, %d skipped (no parseable date), "
                "%d versions written, %d files linked",
                stats["inserted"], stats["updated"], stats["skipped_no_date"],
                stats["versions_written"], stats["files_linked"],
            )
        finally:
            conn.close()

    return 0 if result.ok else 1


if __name__ == "__main__":
    sys.exit(main())
