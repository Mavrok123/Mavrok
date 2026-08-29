"""
Static configuration for the IFSCA (ifsca.gov.in) source.

Everything in here was verified against the live site on 2026-08-27 by
inspecting the site's own DataTables AJAX calls. See README.md for how it
was derived and what is/isn't guaranteed stable.
"""

from __future__ import annotations

from dataclasses import dataclass, field

BASE_URL = "https://www.ifsca.gov.in"

# Server-side DataTables endpoints used by the site itself.
LEGAL_DATA_ENDPOINT = "/Legal/GetLegalData"
INFORMAL_GUIDANCE_ENDPOINT = "/InformalGuidance/GetInformalGuidanceListData"

# File handlers. DownloadFile returns the raw PDF (application/octet-stream,
# %PDF magic bytes). GetFileView returns an HTML viewer wrapper -- do NOT use
# it to fetch bytes, only as the human-facing "source URL".
DOWNLOAD_PATH = "/CommonDirect/DownloadFile"
VIEW_PATH = "/CommonDirect/GetFileView"

# Page on which the Legal Framework section links are rendered. Used for
# runtime discovery of the EncryptedId tokens (see SECTIONS below).
SECTION_DISCOVERY_PATH = "/Legal/Index/wF6kttc1JR8="

DEFAULT_PAGE_SIZE = 100
REQUEST_TIMEOUT = 45
DEFAULT_DELAY_SECONDS = 1.0  # politeness delay between requests
MAX_RETRIES = 4

USER_AGENT = (
    "MavrokRegulatoryScraper/1.0 "
    "(+https://mavrok.in; compliance monitoring; contact: dev@mavrok.in)"
)


@dataclass(frozen=True)
class Section:
    """One Legal Framework section on ifsca.gov.in."""

    key: str                 # stable internal key, used in source_section
    label: str               # human label as rendered on the site
    encrypted_id: str        # EncryptedId token the site passes to the API
    legal_type_id: int       # LegalTypeId observed in returned rows
    document_type: str       # what a single row of this section IS
    # Whether this section's listing page exposes the "Issuing Authority"
    # filter. Only sections with the filter can be authority-tagged.
    supports_authority_filter: bool = False
    enabled: bool = True


# ---------------------------------------------------------------------------
# Legal Framework sections.
#
# `encrypted_id` is an opaque server-side token that appears in the URL
# (/Legal/Index/<token>). It has been stable in observation, but it is
# *encrypted server-side*, so treat these as a FALLBACK only: the scraper
# re-discovers them from the live nav on every run and logs a warning if any
# token has changed. See client.discover_sections().
# ---------------------------------------------------------------------------
SECTIONS: tuple[Section, ...] = (
    Section("act", "Act", "sKCVtbX6J9o=", 2, "Act"),
    Section("rules", "Rules", "E4H-JzPpHlE=", 3, "Rule"),
    Section("regulations", "Regulations", "ogGPf3wx5GE=", 9, "Regulation"),
    Section("notification", "Notification", "zcGvy-Iqfcg=", 4, "Notification"),
    Section(
        "circular", "Circular", "wF6kttc1JR8=", 5, "Circular",
        supports_authority_filter=True,
    ),
    Section("guidelines", "Guidelines", "mizvnmwVAgs=", 6, "Guideline"),
    Section("faqs", "FAQs", "sJuO5ldyNL0=", 8, "FAQ"),
    Section(
        "aml_cft_kyc", "AML, CFT and KYC Compliance", "TCce8MyOmco=", 7,
        "AML/CFT/KYC Compliance",
    ),
)

SECTIONS_BY_KEY = {s.key: s for s in SECTIONS}

# Informal Guidance lives on a different controller and its list rows carry NO
# file reference -- only an id, title and date. It is scraped metadata-only.
#
# NOT ENABLED BY DEFAULT. During testing (2026-08-27) this endpoint answered
# correctly at first and then began returning an HTML error page for byte-
# identical replays of the site's own request, including after a fresh page
# load, while /Legal/GetLegalData kept working throughout. That looks like
# per-endpoint throttling or a WAF rule, but the cause was NOT established.
# Enable it with --sections informal_guidance after confirming it behaves,
# rather than having the daily job report an error every morning. The section
# holds 6 entries and no attachments, so nothing material is lost meanwhile.
INFORMAL_GUIDANCE_SECTION = Section(
    key="informal_guidance",
    label="Informal Guidance",
    encrypted_id="",
    legal_type_id=-1,
    document_type="Informal Guidance",
    enabled=False,
)

# Issuing authorities as exposed by the site's own dropdown (AIlistType).
ISSUING_AUTHORITIES: dict[int, str] = {
    1: "Central Board of Direct Taxes",
    2: "Department of Commerce",
    3: "Department of Economic Affairs",
    4: "Department of Financial Services",
    5: "Department of Revenue",
    6: "Insurance Regulatory and Development Authority of India",
    7: "Ministry of Corporate Affairs",
    8: "Ministry of Law And Justice",
    9: "Reserve Bank of India",
    10: "Securities and Exchange Board of India",
    11: "International Financial Services Centres Authority",
    12: "Directorate General of Civil Aviation",
}


@dataclass
class ScrapeConfig:
    """Runtime knobs. All overridable from env / CLI."""

    sections: list[str] = field(
        default_factory=lambda: [s.key for s in SECTIONS if s.enabled]
    )
    page_size: int = DEFAULT_PAGE_SIZE
    delay_seconds: float = DEFAULT_DELAY_SECONDS
    tag_issuing_authority: bool = True
    download_pdfs: bool = True
    extract_text: bool = True
    s3_bucket: str | None = None
    s3_prefix: str = "regulatory-sources/ifsca"
    max_pdf_bytes: int = 60 * 1024 * 1024
    dry_run: bool = False
