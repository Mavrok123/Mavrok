"""
Postgres upsert into Mavrok's actual compliance schema
(mavrok_compliance_schema_v4.sql) -- NOT the generic `source_documents`
staging table this module originally assumed.

Three tables, matching what each already exists to do:
  - `circulars`         the document itself. Upserted on
                         (source_id, external_source_key), same pattern the
                         NSE ingestion worker (server/) uses.
  - `circular_versions` extracted PDF text, one row per distinct content_hash
                         seen for a circular -- "immutable snapshots ... as
                         source content changes or is re-processed" is
                         exactly this table's documented purpose.
  - `files` / `circular_files`
                         only touched when a PDF was actually uploaded to S3
                         (doc.s3_bucket/doc.s3_key set), so the stored object
                         is discoverable from the schema instead of only
                         living in circulars.metadata.

`circulars.issue_date` is NOT NULL, but the parser deliberately returns
`document_date = None` for unparseable dates rather than guessing one. Rows
with no parseable date are skipped here (counted, not silently dropped) --
consistent with the same "never guess a compliance-relevant date" rule the
parser already follows.
"""

from __future__ import annotations

import json
import logging
from typing import Any, Iterable

from .models import SourceDocument

log = logging.getLogger(__name__)

# circulars.circular_type is a CHECK constraint over a fixed enum that has no
# entry for most IFSCA section types (Act/Rule/Regulation/FAQ/...). Map what
# fits; everything else becomes 'other' with the real IFSCA type preserved in
# metadata.ifscaDocumentType so nothing is lost, just coarsely bucketed.
_CIRCULAR_TYPE_MAP = {
    "Circular": "circular",
    "Notification": "notification",
    "Guideline": "guideline",
}


def _circular_type_for(doc: SourceDocument) -> str:
    if "master circular" in (doc.title or "").lower():
        return "master_circular"
    return _CIRCULAR_TYPE_MAP.get(doc.document_type, "other")


UPSERT_CIRCULAR_SQL = """
    INSERT INTO circulars (
        regulator_id, circular_number, title, circular_type, issue_date,
        source_url, source_id, intake_method, external_source_key, metadata
    )
    VALUES (
        %(regulator_id)s, %(circular_number)s, %(title)s, %(circular_type)s, %(issue_date)s,
        %(source_url)s, %(source_id)s, 'automatic', %(external_source_key)s, %(metadata)s::jsonb
    )
    ON CONFLICT (source_id, external_source_key) WHERE external_source_key IS NOT NULL
    DO UPDATE SET
        title = EXCLUDED.title,
        circular_number = EXCLUDED.circular_number,
        circular_type = EXCLUDED.circular_type,
        issue_date = EXCLUDED.issue_date,
        source_url = EXCLUDED.source_url,
        metadata = EXCLUDED.metadata,
        updated_at = now()
    RETURNING id, (xmax = 0) AS inserted
"""

LATEST_VERSION_SQL = """
    SELECT version_no, source_hash FROM circular_versions
    WHERE circular_id = %(circular_id)s
    ORDER BY version_no DESC LIMIT 1
"""

INSERT_VERSION_SQL = """
    INSERT INTO circular_versions (circular_id, version_no, title, extracted_text, source_url, source_hash)
    VALUES (%(circular_id)s, %(version_no)s, %(title)s, %(extracted_text)s, %(source_url)s, %(source_hash)s)
"""

UPSERT_FILE_SQL = """
    INSERT INTO files (storage_provider, storage_key, original_name, mime_type, byte_size, checksum_sha256)
    VALUES ('s3', %(storage_key)s, %(original_name)s, 'application/pdf', %(byte_size)s, %(checksum)s)
    ON CONFLICT (storage_key) DO UPDATE SET checksum_sha256 = EXCLUDED.checksum_sha256
    RETURNING id
"""

LINK_FILE_SQL = """
    INSERT INTO circular_files (circular_id, file_id) VALUES (%(circular_id)s, %(file_id)s)
    ON CONFLICT (circular_id, file_id) DO NOTHING
"""

LOAD_SOURCE_SQL = """
    SELECT id, regulator_id FROM circular_sources
    WHERE config->>'provider' = 'ifsca' AND is_active = true
    LIMIT 1
"""


def _row_get(row: Any, index: int, key: str) -> Any:
    """Read a result row by position or key -- tolerant of either a plain
    tuple cursor (the default for both psycopg2 and psycopg3, which is what
    connect_from_env() below produces) or a dict-row cursor a caller may have
    configured on the connection themselves."""
    return row[key] if isinstance(row, dict) else row[index]


class SourceDocumentRepository:
    def __init__(self, connection):
        self.conn = connection
        self._source_id: str | None = None
        self._regulator_id: str | None = None

    def _load_source(self, cur) -> tuple[str, str]:
        if self._source_id is None:
            cur.execute(LOAD_SOURCE_SQL)
            row = cur.fetchone()
            if row is None:
                raise RuntimeError(
                    "No active IFSCA circular_sources row found -- run "
                    "sql/001_ifsca_seed.sql against the compliance DB first."
                )
            self._source_id = _row_get(row, 0, "id")
            self._regulator_id = _row_get(row, 1, "regulator_id")
        return self._source_id, self._regulator_id

    def _upsert_circular(self, cur, doc: SourceDocument, source_id: str, regulator_id: str) -> tuple[str, bool]:
        metadata = {
            "section": doc.source_section,
            "ifscaDocumentType": doc.document_type,
            "issuingAuthority": doc.issuing_authority,
            "fileId": doc.file_id,
            "fileName": doc.file_name,
            "fileBytes": doc.file_bytes,
            "fileSha256": doc.file_sha256,
            "extractionStatus": doc.extraction_status,
            "extractionNote": doc.extraction_note,
        }
        cur.execute(
            UPSERT_CIRCULAR_SQL,
            {
                "regulator_id": regulator_id,
                "circular_number": None,
                "title": doc.title,
                "circular_type": _circular_type_for(doc),
                "issue_date": doc.document_date,
                "source_url": doc.file_url or doc.source_url,
                "source_id": source_id,
                "external_source_key": doc.external_id,
                "metadata": json.dumps(metadata, ensure_ascii=False, default=str),
            },
        )
        row = cur.fetchone()
        return _row_get(row, 0, "id"), bool(_row_get(row, 1, "inserted"))

    def _maybe_write_version(self, cur, circular_id: str, doc: SourceDocument) -> bool:
        if not doc.extracted_text:
            return False
        cur.execute(LATEST_VERSION_SQL, {"circular_id": circular_id})
        latest = cur.fetchone()
        latest_version_no = _row_get(latest, 0, "version_no") if latest else 0
        latest_hash = _row_get(latest, 1, "source_hash") if latest else None
        if latest is not None and latest_hash == doc.content_hash:
            return False
        cur.execute(
            INSERT_VERSION_SQL,
            {
                "circular_id": circular_id,
                "version_no": latest_version_no + 1,
                "title": doc.title,
                "extracted_text": doc.extracted_text,
                "source_url": doc.file_url or doc.source_url,
                "source_hash": doc.content_hash,
            },
        )
        return True

    def _link_file(self, cur, circular_id: str, doc: SourceDocument) -> bool:
        if not (doc.s3_bucket and doc.s3_key):
            return False
        cur.execute(
            UPSERT_FILE_SQL,
            {
                "storage_key": f"{doc.s3_bucket}/{doc.s3_key}",
                "original_name": doc.file_name or doc.s3_key,
                "byte_size": doc.file_bytes,
                "checksum": doc.file_sha256,
            },
        )
        file_row = cur.fetchone()
        file_id = _row_get(file_row, 0, "id")
        cur.execute(LINK_FILE_SQL, {"circular_id": circular_id, "file_id": file_id})
        return True

    def upsert_many(self, documents: Iterable[SourceDocument]) -> dict[str, int]:
        stats = {"inserted": 0, "updated": 0, "skipped_no_date": 0, "versions_written": 0, "files_linked": 0}
        with self.conn.cursor() as cur:
            source_id, regulator_id = self._load_source(cur)
            for doc in documents:
                if doc.document_date is None:
                    log.warning("skipping %s: no parseable issue date, not writing a guessed one",
                                doc.external_id)
                    stats["skipped_no_date"] += 1
                    continue

                circular_id, inserted = self._upsert_circular(cur, doc, source_id, regulator_id)
                stats["inserted" if inserted else "updated"] += 1

                if self._maybe_write_version(cur, circular_id, doc):
                    stats["versions_written"] += 1

                if self._link_file(cur, circular_id, doc):
                    stats["files_linked"] += 1

        self.conn.commit()
        return stats


def connect_from_env():
    """psycopg (v3) or psycopg2 connection built from standard PG* env vars."""
    import os

    dsn = os.environ.get("DATABASE_URL")
    kwargs = {}
    if not dsn:
        kwargs = dict(
            host=os.environ["PGHOST"],
            port=int(os.environ.get("PGPORT", 5432)),
            dbname=os.environ["PGDATABASE"],
            user=os.environ["PGUSER"],
            password=os.environ["PGPASSWORD"],
            sslmode=os.environ.get("PGSSLMODE", "require"),
        )
    try:
        import psycopg  # type: ignore

        return psycopg.connect(dsn) if dsn else psycopg.connect(**kwargs)
    except ImportError:
        import psycopg2  # type: ignore

        return psycopg2.connect(dsn) if dsn else psycopg2.connect(**kwargs)
