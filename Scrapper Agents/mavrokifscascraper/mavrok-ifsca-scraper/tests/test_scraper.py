"""End-to-end scraper tests against a stub HTTP client (no network)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from mavrok_scrapers.sources.ifsca.client import IfscaClient
from mavrok_scrapers.sources.ifsca.config import SECTIONS_BY_KEY, ScrapeConfig
from mavrok_scrapers.sources.ifsca.scraper import IfscaScraper
from tests.fixtures import CIRCULAR_ROWS, INFORMAL_GUIDANCE_ROWS

CIRCULAR = SECTIONS_BY_KEY["circular"]

# A tiny but genuinely valid one-page PDF with a text layer.
MINIMAL_PDF = (
    b"%PDF-1.4\n"
    b"1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n"
    b"2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj\n"
    b"3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]"
    b"/Resources<</Font<</F1 4 0 R>>>>/Contents 5 0 R>>endobj\n"
    b"4 0 obj<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>endobj\n"
    b"5 0 obj<</Length 52>>stream\n"
    b"BT /F1 12 Tf 20 100 Td (IFSCA CIRCULAR TEXT) Tj ET\n"
    b"endstream endobj\n"
    b"trailer<</Root 1 0 R>>\n"
)


class StubClient(IfscaClient):
    """Replays fixture data; performs no HTTP."""

    def __init__(self, authority_map=None, pdf_bytes=MINIMAL_PDF, fail_download=False):
        self.delay_seconds = 0
        self._draw = 0
        self._last_request_at = 0.0
        self.authority_map = authority_map or {}
        self.pdf_bytes = pdf_bytes
        self.fail_download = fail_download
        self.download_calls = 0

    def verify_section_tokens(self):
        return []

    def live_token_for(self, label):
        return None

    def iter_legal_rows(self, encrypted_id, page_size, authority_id=""):
        if authority_id == "":
            yield from CIRCULAR_ROWS
        else:
            for row in CIRCULAR_ROWS:
                if self.authority_map.get(row.get("LegalId")) == authority_id:
                    yield row

    def iter_informal_guidance_rows(self, page_size=100):
        yield from INFORMAL_GUIDANCE_ROWS

    def download_file(self, file_id, file_name, max_bytes):
        self.download_calls += 1
        if self.fail_download:
            raise RuntimeError("simulated 503")
        return self.pdf_bytes


def _config(**kw):
    base = dict(sections=["circular"], download_pdfs=False, extract_text=False,
                tag_issuing_authority=False, dry_run=True)
    base.update(kw)
    return ScrapeConfig(**base)


def test_scrapes_a_section_and_drops_junk_rows():
    result = IfscaScraper(_config(), client=StubClient()).run()
    assert result.ok
    assert result.section_counts["circular"] == 3       # 4 fixture rows, 1 titleless
    assert result.site_totals["circular"] == 404


def test_count_mismatch_against_site_total_is_warned_not_silent():
    result = IfscaScraper(_config(), client=StubClient()).run()
    assert any("site reports 404" in w for w in result.warnings)


def test_authority_tagging_uses_the_sites_own_filter():
    stub = StubClient(authority_map={930: 11, 929: 10})
    result = IfscaScraper(_config(tag_issuing_authority=True), client=stub).run()
    by_id = {d.external_id: d for d in result.documents}
    assert by_id["ifsca:5:930"].issuing_authority == \
        "International Financial Services Centres Authority"
    assert by_id["ifsca:5:929"].issuing_authority == \
        "Securities and Exchange Board of India"
    assert by_id["ifsca:5:901"].issuing_authority is None   # untagged, not guessed


def test_pdf_download_and_text_extraction():
    stub = StubClient()
    result = IfscaScraper(
        _config(download_pdfs=True, extract_text=True), client=stub
    ).run()
    doc = next(d for d in result.documents if d.external_id == "ifsca:5:930")
    assert stub.download_calls == 2          # only the 2 rows that have attachments
    assert doc.file_sha256 and doc.file_bytes == len(MINIMAL_PDF)
    assert doc.extraction_status in ("ok", "empty")
    if doc.extraction_status == "ok":
        assert "IFSCA" in (doc.extracted_text or "")


def test_download_failure_is_recorded_not_swallowed():
    stub = StubClient(fail_download=True)
    result = IfscaScraper(_config(download_pdfs=True), client=stub).run()
    doc = next(d for d in result.documents if d.external_id == "ifsca:5:930")
    assert doc.extraction_status == "failed"
    assert "simulated 503" in (doc.extraction_note or "")
    assert any("download failed" in w for w in result.warnings)


def test_one_failing_section_does_not_kill_the_run():
    class BrokenClient(StubClient):
        def iter_legal_rows(self, *a, **kw):
            raise RuntimeError("boom")

    result = IfscaScraper(
        _config(sections=["circular", "informal_guidance"]), client=BrokenClient()
    ).run()
    assert not result.ok
    assert any("circular:" in e for e in result.errors)
    assert result.section_counts.get("informal_guidance") == 1   # still scraped


def test_scanned_pdf_reports_empty_rather_than_looking_like_no_content():
    scanned = b"%PDF-1.4\ntrailer<</Root 1 0 R>>\n"
    stub = StubClient(pdf_bytes=scanned)
    result = IfscaScraper(
        _config(download_pdfs=True, extract_text=True), client=stub
    ).run()
    doc = next(d for d in result.documents if d.external_id == "ifsca:5:930")
    assert doc.extraction_status in ("empty", "failed")
    assert doc.extraction_note
