"""S3 storage + PDF text extraction."""

from __future__ import annotations

import hashlib
import io
import logging

from .models import SourceDocument

log = logging.getLogger(__name__)


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def build_s3_key(prefix: str, doc: SourceDocument) -> str:
    legal_id = doc.external_id.rsplit(":", 1)[-1]
    safe_name = (doc.file_name or "document.pdf").replace("/", "_")
    return f"{prefix.rstrip('/')}/{doc.source_section}/{legal_id}/{safe_name}"


class S3Store:
    def __init__(self, bucket: str, prefix: str, client=None):
        import boto3  # imported lazily so the scraper runs without AWS creds

        self.bucket = bucket
        self.prefix = prefix
        self.client = client or boto3.client("s3")

    def exists(self, key: str) -> bool:
        from botocore.exceptions import ClientError

        try:
            self.client.head_object(Bucket=self.bucket, Key=key)
            return True
        except ClientError as exc:
            if exc.response.get("Error", {}).get("Code") in ("404", "NoSuchKey", "NotFound"):
                return False
            raise

    def put_pdf(self, key: str, body: bytes, metadata: dict[str, str] | None = None) -> None:
        self.client.put_object(
            Bucket=self.bucket,
            Key=key,
            Body=body,
            ContentType="application/pdf",
            Metadata={k: v[:1024] for k, v in (metadata or {}).items()},
        )


def extract_pdf_text(data: bytes, max_chars: int = 2_000_000) -> tuple[str, str, str | None]:
    """
    Return (text, status, note).

    status is one of: ok | empty | failed.
    'empty' means the PDF parsed but yielded no text layer -- almost always a
    scanned image. That is reported, never silently treated as an empty
    document, because an empty interpretation input would look like a
    contentless circular downstream.
    """
    try:
        from pdfminer.high_level import extract_text
    except ImportError:  # pragma: no cover
        return "", "failed", "pdfminer.six is not installed"

    try:
        text = extract_text(io.BytesIO(data)) or ""
    except Exception as exc:  # noqa: BLE001
        log.warning("pdf text extraction failed: %s", exc)
        return "", "failed", f"{type(exc).__name__}: {exc}"

    text = text.replace("\x00", "").strip()
    if not text:
        return "", "empty", "no text layer found (likely a scanned image; needs OCR)"
    if len(text) > max_chars:
        text = text[:max_chars]
        return text, "ok", f"truncated to {max_chars} characters"
    return text, "ok", None
