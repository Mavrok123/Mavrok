import sys
import os
from datetime import date

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from mavrok_scrapers.sources.ifsca.config import SECTIONS_BY_KEY
from mavrok_scrapers.sources.ifsca.parser import (
    clean_text, parse_informal_guidance_row, parse_legal_row, parse_site_date,
)
from tests.fixtures import CIRCULAR_ROWS, INFORMAL_GUIDANCE_ROWS

CIRCULAR = SECTIONS_BY_KEY["circular"]


def test_parses_a_real_circular_row():
    doc = parse_legal_row(CIRCULAR_ROWS[0], CIRCULAR)
    assert doc is not None
    assert doc.external_id == "ifsca:5:930"
    assert doc.document_type == "Circular"
    assert doc.document_date == date(2026, 8, 26)
    assert doc.file_url and "/CommonDirect/DownloadFile" in doc.file_url
    assert doc.source_url and "/CommonDirect/GetFileView" in doc.source_url
    assert doc.title.startswith("Requirement for Fund Management Entities")


def test_noise_fields_are_stripped_from_raw_payload():
    doc = parse_legal_row(CIRCULAR_ROWS[0], CIRCULAR)
    assert "UserID" not in doc.raw_payload
    assert "IP_Address" not in doc.raw_payload
    assert "PaginationRequest" not in doc.raw_payload
    assert doc.raw_payload["LegalId"] == 930


def test_row_without_attachment_still_parses():
    doc = parse_legal_row(CIRCULAR_ROWS[2], CIRCULAR)
    assert doc is not None
    assert doc.file_url is None and doc.file_id is None
    assert doc.title == "Master Circular & guidance note"      # entities + whitespace normalised
    assert doc.document_date is None                            # never guessed
    assert doc.source_url.endswith(CIRCULAR.encrypted_id)


def test_row_without_title_is_dropped():
    assert parse_legal_row(CIRCULAR_ROWS[3], CIRCULAR) is None


def test_date_parsing_is_day_first():
    assert parse_site_date("03/04/2026") == date(2026, 4, 3)    # 3 April, not 4 March
    assert parse_site_date("2026-04-03") == date(2026, 4, 3)
    assert parse_site_date("") is None
    assert parse_site_date("garbage") is None


def test_clean_text_handles_entities_and_nbsp():
    assert clean_text("a&nbsp;&amp;  b\n c") == "a & b c"


def test_content_hash_is_stable_and_change_sensitive():
    a = parse_legal_row(CIRCULAR_ROWS[0], CIRCULAR)
    b = parse_legal_row(CIRCULAR_ROWS[0], CIRCULAR)
    assert a.content_hash == b.content_hash

    b.extracted_text = "some extracted text"      # must NOT change the hash
    b.s3_key = "somewhere/else.pdf"
    assert a.content_hash == b.content_hash

    b.file_sha256 = "deadbeef"                    # a replaced PDF MUST change it
    assert a.content_hash != b.content_hash

    c = parse_legal_row(CIRCULAR_ROWS[0], CIRCULAR)
    c.issuing_authority = "Securities and Exchange Board of India"
    assert a.content_hash != c.content_hash


def test_external_ids_are_unique_per_section():
    ids = {
        parse_legal_row(r, CIRCULAR).external_id
        for r in CIRCULAR_ROWS if parse_legal_row(r, CIRCULAR)
    }
    assert len(ids) == 3


def test_informal_guidance_is_metadata_only_and_says_so():
    doc = parse_informal_guidance_row(INFORMAL_GUIDANCE_ROWS[0])
    assert doc.external_id == "ifsca:informal:6"
    assert doc.file_url is None
    assert doc.extraction_status == "not_attempted"
    assert "no attachment" in (doc.extraction_note or "")


def test_every_configured_section_has_a_distinct_legal_type_id():
    type_ids = [s.legal_type_id for s in SECTIONS_BY_KEY.values()]
    assert len(type_ids) == len(set(type_ids))
