"""IFSCA (ifsca.gov.in) regulatory source for the Mavrok platform."""

from .config import SECTIONS, ScrapeConfig
from .models import SourceDocument
from .scraper import IfscaScraper, ScrapeResult, all_section_keys

__all__ = [
    "IfscaScraper",
    "ScrapeConfig",
    "ScrapeResult",
    "SourceDocument",
    "SECTIONS",
    "all_section_keys",
]
