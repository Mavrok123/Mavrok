"""Turn raw IFSCA API rows into normalised SourceDocument records."""

from __future__ import annotations

import html
import logging
import re
from datetime import date, datetime

from .client import IfscaClient
from .config import BASE_URL, INFORMAL_GUIDANCE_SECTION, Section
from .models import SOURCE_KEY, SourceDocument

log = logging.getLogger(__name__)

# Fields on the raw row that are ASP.NET session/user plumbing, not content.
_NOISE_FIELDS = frozenset({
    "UserID", "UserENcId", "RoleID", "DeptID", "UserMode", "ErrorCode",
    "StatusCode", "ErrorMessage", "EncryptedId", "CEncryptedId", "DeletedBy",
    "DeletedOn", "GSTOTPcheck", "IP_Address", "stpid", "IsSubmitted",
    "IsWithdrew", "IsEntity", "IsSuperAdmin", "IsHOD", "IsNOC", "IsCMI",
    "IsStockExchange", "IsClearingCorporation", "IsDepositoryParticipant",
    "EmailId", "HODEmail", "Iscopy", "Isflag_successgeneral", "Isflag_success",
    "IsDINflag_success", "Verification", "LastSessionDate", "currentLogoUrl",
    "currentTitlelogoUrl", "currentTitleRejectlogoUrl", "PaginationRequest",
    "_AIList", "SelectLegalType", "SelectIssuingAuthority", "DivisionList",
    "SubDivisionList",
})

_WHITESPACE = re.compile(r"\s+")


def clean_text(value: str | None) -> str:
    if not value:
        return ""
    text = html.unescape(str(value))
    text = text.replace(" ", " ").replace("​", "")
    return _WHITESPACE.sub(" ", text).strip()


def parse_site_date(value: str | None) -> date | None:
    """
    IFSCA prints dates as dd/MM/yyyy. A few rows carry ISO timestamps instead,
    so both are accepted. Ambiguous or missing values return None rather than
    guessing -- a wrong deadline date is worse than a blank one.
    """
    if not value:
        return None
    raw = str(value).strip()
    for fmt in ("%d/%m/%Y", "%d-%m-%Y", "%Y-%m-%d"):
        try:
            return datetime.strptime(raw[:10], fmt).date()
        except ValueError:
            continue
    try:
        return datetime.fromisoformat(raw.replace("Z", "+00:00")).date()
    except ValueError:
        log.warning("unparseable date %r", value)
        return None


def strip_noise(row: dict) -> dict:
    return {k: v for k, v in row.items() if k not in _NOISE_FIELDS and v is not None}


def parse_legal_row(row: dict, section: Section) -> SourceDocument | None:
    legal_id = row.get("LegalId")
    title = clean_text(row.get("Title"))
    if legal_id is None or not title:
        log.warning("skipping row in section=%s with no LegalId/Title", section.key)
        return None

    file_id = (row.get("PhotoFileID") or "").strip() or None
    file_name = (row.get("PhotoFileName") or "").strip() or None
    file_url = view_url = None
    if file_id and file_name:
        file_url = IfscaClient.download_url(file_id, file_name)
        view_url = IfscaClient.view_url(file_id, file_name)

    return SourceDocument(
        source_key=SOURCE_KEY,
        source_section=section.key,
        external_id=f"{SOURCE_KEY}:{section.legal_type_id}:{legal_id}",
        title=title,
        document_type=section.document_type,
        document_date=parse_site_date(row.get("PublishDate")),
        issuing_authority=None,
        source_url=view_url or f"{BASE_URL}/Legal/Index/{section.encrypted_id}",
        file_url=file_url,
        file_name=file_name,
        file_id=file_id,
        raw_payload=strip_noise(row),
    )


def parse_informal_guidance_row(row: dict) -> SourceDocument | None:
    ig_id = row.get("InformalGuidanceId")
    title = clean_text(row.get("Title"))
    if ig_id is None or not title:
        return None
    section = INFORMAL_GUIDANCE_SECTION
    return SourceDocument(
        source_key=SOURCE_KEY,
        source_section=section.key,
        external_id=f"{SOURCE_KEY}:informal:{ig_id}",
        title=title,
        document_type=section.document_type,
        document_date=parse_site_date(row.get("Date")),
        issuing_authority="International Financial Services Centres Authority",
        source_url=f"{BASE_URL}/InformalGuidance/Index",
        file_url=None,
        file_name=None,
        file_id=None,
        extraction_status="not_attempted",
        extraction_note=(
            "Informal Guidance listing rows expose no attachment reference; "
            "metadata only."
        ),
        raw_payload=strip_noise(row),
    )
