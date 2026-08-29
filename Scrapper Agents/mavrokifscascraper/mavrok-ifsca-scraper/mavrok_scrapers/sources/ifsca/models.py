"""
Normalised record shape.

An in-memory representation only -- parser.py produces these, scraper.py
collects and enriches them (file download, S3, text extraction), and
repository.py maps them onto Mavrok's actual `circulars` / `circular_versions`
/ `files` tables. See repository.py for the mapping; nothing else in this
package should assume a particular DB shape.
"""

from __future__ import annotations

import hashlib
import json
from dataclasses import dataclass, field, asdict
from datetime import date, datetime, timezone
from typing import Any

SOURCE_KEY = "ifsca"


@dataclass
class SourceDocument:
    source_key: str                      # always "ifsca"
    source_section: str                  # circular | regulations | act | ...
    external_id: str                     # stable: ifsca:<legal_type_id>:<legal_id>
    title: str
    document_type: str                   # Circular | Regulation | Act | ...
    document_date: date | None           # PublishDate as printed on the site
    issuing_authority: str | None        # None until authority tagging runs
    source_url: str                      # human-facing page/viewer URL
    file_url: str | None                 # direct PDF download URL
    file_name: str | None
    file_id: str | None                  # IFSCA's PhotoFileID
    file_sha256: str | None = None
    file_bytes: int | None = None
    s3_bucket: str | None = None
    s3_key: str | None = None
    extracted_text: str | None = None
    extraction_status: str = "not_attempted"   # ok | empty | failed | not_attempted
    extraction_note: str | None = None
    raw_payload: dict[str, Any] = field(default_factory=dict)
    scraped_at: datetime = field(
        default_factory=lambda: datetime.now(timezone.utc)
    )

    # -- derived -----------------------------------------------------------

    @property
    def content_hash(self) -> str:
        """
        Change-detection hash. Deliberately EXCLUDES extracted_text and S3
        location so that a re-extraction does not look like a new revision,
        but INCLUDES file_sha256 so a silently replaced PDF does.
        """
        basis = "|".join([
            self.source_key,
            self.source_section,
            self.external_id,
            (self.title or "").strip(),
            self.document_date.isoformat() if self.document_date else "",
            self.issuing_authority or "",
            self.file_id or "",
            self.file_name or "",
            self.file_sha256 or "",
        ])
        return hashlib.sha256(basis.encode("utf-8")).hexdigest()

    def to_row(self) -> dict[str, Any]:
        d = asdict(self)
        d["document_date"] = self.document_date.isoformat() if self.document_date else None
        d["scraped_at"] = self.scraped_at.isoformat()
        d["raw_payload"] = json.dumps(self.raw_payload, ensure_ascii=False, default=str)
        d["content_hash"] = self.content_hash
        return d
