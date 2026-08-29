"""IFSCA scraper orchestration."""

from __future__ import annotations

import logging
from dataclasses import dataclass, field

from .client import IfscaClient
from .config import (
    INFORMAL_GUIDANCE_SECTION,
    ISSUING_AUTHORITIES,
    SECTIONS,
    SECTIONS_BY_KEY,
    ScrapeConfig,
    Section,
)
from .models import SourceDocument
from .parser import parse_informal_guidance_row, parse_legal_row
from .storage import S3Store, build_s3_key, extract_pdf_text, sha256_hex

log = logging.getLogger(__name__)


@dataclass
class ScrapeResult:
    documents: list[SourceDocument] = field(default_factory=list)
    section_counts: dict[str, int] = field(default_factory=dict)
    site_totals: dict[str, int] = field(default_factory=dict)
    warnings: list[str] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)

    @property
    def ok(self) -> bool:
        return not self.errors


class IfscaScraper:
    def __init__(self, config: ScrapeConfig | None = None,
                 client: IfscaClient | None = None):
        self.config = config or ScrapeConfig()
        self.client = client or IfscaClient(delay_seconds=self.config.delay_seconds)
        self._s3: S3Store | None = None
        if self.config.s3_bucket and self.config.download_pdfs:
            self._s3 = S3Store(self.config.s3_bucket, self.config.s3_prefix)

    # -- public ------------------------------------------------------------

    def run(self) -> ScrapeResult:
        result = ScrapeResult()
        result.warnings.extend(self.client.verify_section_tokens())
        for warning in result.warnings:
            log.warning("token check: %s", warning)

        for key in self.config.sections:
            try:
                if key == INFORMAL_GUIDANCE_SECTION.key:
                    docs = self._scrape_informal_guidance()
                else:
                    section = SECTIONS_BY_KEY.get(key)
                    if section is None:
                        result.errors.append(f"unknown section {key!r}")
                        continue
                    docs, total = self._scrape_legal_section(section)
                    result.site_totals[key] = total
                    if total and len(docs) != total:
                        result.warnings.append(
                            f"{key}: site reports {total} entries, captured {len(docs)}"
                        )
                result.documents.extend(docs)
                result.section_counts[key] = len(docs)
                log.info("section %s: %d documents", key, len(docs))
            except Exception as exc:  # noqa: BLE001 - one bad section must not kill the run
                log.exception("section %s failed", key)
                result.errors.append(f"{key}: {type(exc).__name__}: {exc}")

        if self.config.download_pdfs:
            self._attach_files(result)
        return result

    # -- sections ----------------------------------------------------------

    def _resolve_token(self, section: Section) -> str:
        live = self.client.live_token_for(section.label)
        return live or section.encrypted_id

    def _scrape_legal_section(self, section: Section) -> tuple[list[SourceDocument], int]:
        token = self._resolve_token(section)
        docs: dict[str, SourceDocument] = {}
        total = 0
        for row in self.client.iter_legal_rows(token, self.config.page_size):
            total = max(total, int((row.get("PaginationRequest") or {}).get("TotalRecord") or 0))
            doc = parse_legal_row(row, section)
            if doc is not None:
                docs[doc.external_id] = doc

        if self.config.tag_issuing_authority and section.supports_authority_filter:
            self._tag_authorities(section, token, docs)

        return list(docs.values()), total

    def _tag_authorities(self, section: Section, token: str,
                         docs: dict[str, SourceDocument]) -> None:
        """
        The list endpoint returns IssuingAuthorityId = 0 for every row, so the
        only way to know who issued a circular is to re-query the list once per
        authority using the site's own filter and record which ids come back.
        """
        tagged = 0
        for authority_id, authority_name in ISSUING_AUTHORITIES.items():
            try:
                for row in self.client.iter_legal_rows(
                    token, self.config.page_size, authority_id=authority_id
                ):
                    legal_id = row.get("LegalId")
                    if legal_id is None:
                        continue
                    key = f"ifsca:{section.legal_type_id}:{legal_id}"
                    doc = docs.get(key)
                    if doc is not None and doc.issuing_authority is None:
                        doc.issuing_authority = authority_name
                        tagged += 1
            except Exception as exc:  # noqa: BLE001
                log.warning("authority tagging failed for %s / %s: %s",
                            section.key, authority_name, exc)
        untagged = sum(1 for d in docs.values() if d.issuing_authority is None)
        log.info("section %s: tagged %d, untagged %d", section.key, tagged, untagged)

    def _scrape_informal_guidance(self) -> list[SourceDocument]:
        docs: list[SourceDocument] = []
        for row in self.client.iter_informal_guidance_rows(self.config.page_size):
            doc = parse_informal_guidance_row(row)
            if doc is not None:
                docs.append(doc)
        return docs

    # -- files -------------------------------------------------------------

    def _attach_files(self, result: ScrapeResult) -> None:
        for doc in result.documents:
            if not doc.file_id or not doc.file_name:
                continue
            try:
                data = self.client.download_file(
                    doc.file_id, doc.file_name, self.config.max_pdf_bytes
                )
            except Exception as exc:  # noqa: BLE001
                msg = f"{doc.external_id}: download failed: {exc}"
                log.warning(msg)
                result.warnings.append(msg)
                doc.extraction_status = "failed"
                doc.extraction_note = f"download failed: {exc}"
                continue

            doc.file_bytes = len(data)
            doc.file_sha256 = sha256_hex(data)

            if self._s3 is not None and not self.config.dry_run:
                key = build_s3_key(self.config.s3_prefix, doc)
                try:
                    if not self._s3.exists(key):
                        self._s3.put_pdf(key, data, metadata={
                            "external-id": doc.external_id,
                            "sha256": doc.file_sha256,
                            "source-section": doc.source_section,
                        })
                    doc.s3_bucket = self._s3.bucket
                    doc.s3_key = key
                except Exception as exc:  # noqa: BLE001
                    msg = f"{doc.external_id}: S3 upload failed: {exc}"
                    log.warning(msg)
                    result.warnings.append(msg)

            if self.config.extract_text:
                text, status, note = extract_pdf_text(data)
                doc.extracted_text = text or None
                doc.extraction_status = status
                doc.extraction_note = note


def all_section_keys() -> list[str]:
    return [s.key for s in SECTIONS] + [INFORMAL_GUIDANCE_SECTION.key]
