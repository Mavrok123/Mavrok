"""
HTTP client for ifsca.gov.in.

The site's Circular / Regulations / etc. pages are server-side DataTables.
The browser issues a GET to /Legal/GetLegalData with the full DataTables
parameter set plus a handful of IFSCA-specific parameters. If the DataTables
parameters (columns[], order[], search[]) are omitted the ASP.NET model binder
fails and the endpoint returns an HTML error page instead of JSON -- so this
client always sends the complete set.
"""

from __future__ import annotations

import logging
import random
import re
import time
from typing import Any, Iterator
from urllib.parse import urlencode

import requests

from .config import (
    BASE_URL,
    DOWNLOAD_PATH,
    INFORMAL_GUIDANCE_ENDPOINT,
    LEGAL_DATA_ENDPOINT,
    MAX_RETRIES,
    REQUEST_TIMEOUT,
    SECTION_DISCOVERY_PATH,
    SECTIONS,
    USER_AGENT,
    VIEW_PATH,
)

log = logging.getLogger(__name__)

# The five columns the site's Legal table declares, in order.
_LEGAL_COLUMNS = ["RowNum", "PublishDate", "Title", "", ""]
_INFORMAL_COLUMNS = ["RowNum", "Date", "Title"]


def _datatables_params(columns: list[str], order_col: int = 0,
                       order_dir: str = "desc") -> list[tuple[str, Any]]:
    """
    Reproduce the DataTables request payload the site sends, IN THE SAME ORDER.

    Returned as an ordered list of pairs rather than a dict because the exact
    wire shape matters here -- see the note on SortCol/SortType in
    _legal_params().
    """
    params: list[tuple[str, Any]] = []
    for i, col in enumerate(columns):
        params.append((f"columns[{i}][data]", col))
        params.append((f"columns[{i}][name]", ""))
        params.append((f"columns[{i}][searchable]", "true"))
        params.append((f"columns[{i}][orderable]", "true"))
        params.append((f"columns[{i}][search][value]", ""))
        params.append((f"columns[{i}][search][regex]", "false"))
    params.append(("order[0][column]", order_col))
    params.append(("order[0][dir]", order_dir))
    return params


def _legal_params(encrypted_id: str, draw: int, page_number: int, page_size: int,
                  authority_id: int | str = "") -> list[tuple[str, Any]]:
    """
    Build the exact parameter list /Legal/GetLegalData accepts.

    IMPORTANT -- verified against the live endpoint on 2026-08-27:
    the site's own JS declares SortCol/SortType but leaves them `undefined`,
    so jQuery omits them from the query string. If they ARE sent (even empty),
    the endpoint returns an HTML error page instead of JSON. Do not add them.
    """
    params = _datatables_params(_LEGAL_COLUMNS)
    params = [("draw", draw)] + params
    params += [
        ("start", (page_number - 1) * page_size),
        ("length", page_size),
        ("search[value]", ""),
        ("search[regex]", "false"),
        ("PageNumber", page_number),
        ("PageSize", page_size),
        ("SearchText", ""),
        ("EncryptedId", encrypted_id),
        ("DateFrom", ""),
        ("DateTo", ""),
        ("AIlistType", "" if authority_id == "" else authority_id),
    ]
    return params


def _informal_params(draw: int, page_number: int, page_size: int) -> list[tuple[str, Any]]:
    """
    Parameters for /InformalGuidance/GetInformalGuidanceListData.

    This endpoint DOES receive SortCol/SortType from the site (as empty
    strings), so they are sent here. The two endpoints differ; do not unify
    them without re-testing both.
    """
    params = _datatables_params(_INFORMAL_COLUMNS)
    params = [("draw", draw)] + params
    params += [
        ("start", (page_number - 1) * page_size),
        ("length", page_size),
        ("search[value]", ""),
        ("search[regex]", "false"),
        ("PageNumber", page_number),
        ("PageSize", page_size),
        ("SearchText", ""),
        ("SortCol", ""),
        ("SortType", ""),
        ("DateFrom", ""),
        ("DateTo", ""),
        ("DivisionId", 0),
        ("SubDivisionId", 0),
    ]
    return params


class IfscaClient:
    def __init__(self, delay_seconds: float = 1.0, session: requests.Session | None = None):
        self.delay_seconds = delay_seconds
        self.session = session or requests.Session()
        self.session.headers.update({
            "User-Agent": USER_AGENT,
            "Accept": "application/json, text/javascript, */*; q=0.01",
            "X-Requested-With": "XMLHttpRequest",
            "Referer": BASE_URL + SECTION_DISCOVERY_PATH,
        })
        self._draw = 0
        self._last_request_at = 0.0

    # -- low level ---------------------------------------------------------

    def _throttle(self) -> None:
        elapsed = time.time() - self._last_request_at
        if elapsed < self.delay_seconds:
            time.sleep(self.delay_seconds - elapsed)
        self._last_request_at = time.time()

    def _get(self, path: str, params: dict[str, Any] | None = None,
             expect_json: bool = True, stream: bool = False) -> requests.Response:
        url = BASE_URL + path
        last_error: Exception | None = None
        for attempt in range(1, MAX_RETRIES + 1):
            self._throttle()
            try:
                resp = self.session.get(
                    url, params=params, timeout=REQUEST_TIMEOUT, stream=stream
                )
                if resp.status_code >= 500:
                    raise requests.HTTPError(f"HTTP {resp.status_code}")
                resp.raise_for_status()
                if expect_json:
                    ctype = resp.headers.get("Content-Type", "")
                    if "json" not in ctype.lower():
                        # The endpoint answers with an HTML error page when the
                        # parameter set is incomplete or the token is stale.
                        raise ValueError(
                            f"expected JSON from {path}, got {ctype!r} "
                            f"({len(resp.content)} bytes)"
                        )
                return resp
            except Exception as exc:  # noqa: BLE001 - retried below
                last_error = exc
                backoff = min(30.0, (2 ** attempt)) + random.uniform(0, 0.75)
                log.warning("GET %s attempt %d/%d failed: %s (retry in %.1fs)",
                            path, attempt, MAX_RETRIES, exc, backoff)
                if attempt < MAX_RETRIES:
                    time.sleep(backoff)
        raise RuntimeError(f"GET {path} failed after {MAX_RETRIES} attempts: {last_error}")

    def _next_draw(self) -> int:
        self._draw += 1
        return self._draw

    # -- section discovery -------------------------------------------------

    def discover_sections(self) -> dict[str, str]:
        """
        Re-read the Legal Framework nav and return {label: encrypted_id}.

        The EncryptedId tokens are produced server-side. They have been stable,
        but re-discovering them each run means a key rotation on IFSCA's side
        degrades to a warning instead of a silent empty scrape.
        """
        resp = self._get(SECTION_DISCOVERY_PATH, expect_json=False)
        html = resp.text
        found: dict[str, str] = {}
        # The site currently renders these as absolute URLs
        # (href="https://ifsca.gov.in/Legal/Index/...") rather than the
        # relative form ("/Legal/Index/...") assumed originally -- verified
        # live on 2026-08-27, this is what silently zeroed out every run's
        # token-drift check. The optional scheme+host prefix covers both forms.
        pattern = re.compile(
            r'<a[^>]+href="(?:https?://[^/"]+)?/Legal/Index/([^"]+)"[^>]*>(.*?)</a>',
            re.IGNORECASE | re.DOTALL,
        )
        for match in pattern.finditer(html):
            token, label_html = match.group(1), match.group(2)
            label = re.sub(r"<[^>]+>", "", label_html)
            label = re.sub(r"\s+", " ", label).strip()
            if label and label not in found:
                found[label] = token
        return found

    def verify_section_tokens(self) -> list[str]:
        """Return a list of human-readable warnings about token drift."""
        warnings: list[str] = []
        try:
            live = self.discover_sections()
        except Exception as exc:  # noqa: BLE001
            return [f"could not verify section tokens: {exc}"]
        if not live:
            return ["section discovery found no /Legal/Index links -- site markup may have changed"]
        by_label = {k.casefold(): v for k, v in live.items()}
        for section in SECTIONS:
            live_token = by_label.get(section.label.casefold())
            if live_token is None:
                warnings.append(
                    f"section '{section.label}' no longer present in the site nav"
                )
            elif live_token != section.encrypted_id:
                warnings.append(
                    f"section '{section.label}' token changed on the site "
                    f"(config is stale; using the live token)"
                )
        return warnings

    def live_token_for(self, label: str) -> str | None:
        try:
            live = {k.casefold(): v for k, v in self.discover_sections().items()}
        except Exception:  # noqa: BLE001
            return None
        return live.get(label.casefold())

    # -- Legal Framework listings -----------------------------------------

    def fetch_legal_page(self, encrypted_id: str, page_number: int, page_size: int,
                         authority_id: int | str = "") -> tuple[list[dict], int]:
        """Return (rows, total_record_count) for one page of one section."""
        params = _legal_params(
            encrypted_id, self._next_draw(), page_number, page_size, authority_id
        )
        resp = self._get(LEGAL_DATA_ENDPOINT, params=params)
        payload = resp.json()
        data = payload.get("data") or {}
        rows = data.get("LegalMasterModelList") or []
        total = 0
        if rows:
            total = int((rows[0].get("PaginationRequest") or {}).get("TotalRecord") or 0)
        return rows, total

    def iter_legal_rows(self, encrypted_id: str, page_size: int,
                        authority_id: int | str = "") -> Iterator[dict]:
        page = 1
        seen = 0
        total: int | None = None
        while True:
            rows, reported_total = self.fetch_legal_page(
                encrypted_id, page, page_size, authority_id
            )
            if total is None:
                total = reported_total
            if not rows:
                break
            for row in rows:
                yield row
            seen += len(rows)
            if total and seen >= total:
                break
            if len(rows) < page_size:
                break
            page += 1
            if page > 500:  # hard stop; nothing on this site is that large
                log.error("pagination guard tripped for token=%s", encrypted_id[:6])
                break

    # -- Informal Guidance -------------------------------------------------

    def iter_informal_guidance_rows(self, page_size: int = 100) -> Iterator[dict]:
        params = _informal_params(self._next_draw(), 1, page_size)
        resp = self._get(INFORMAL_GUIDANCE_ENDPOINT, params=params)
        payload = resp.json()
        rows = payload.get("data")
        if isinstance(rows, list):
            yield from rows

    # -- files -------------------------------------------------------------

    @staticmethod
    def download_url(file_id: str, file_name: str) -> str:
        return f"{BASE_URL}{DOWNLOAD_PATH}?" + urlencode(
            {"id": file_id, "fileName": file_name}
        )

    @staticmethod
    def view_url(file_id: str, file_name: str) -> str:
        return f"{BASE_URL}{VIEW_PATH}?" + urlencode(
            {"id": file_id, "fileName": file_name, "TitleName": "Legal"}
        )

    def download_file(self, file_id: str, file_name: str,
                      max_bytes: int) -> bytes:
        resp = self._get(
            DOWNLOAD_PATH,
            params={"id": file_id, "fileName": file_name},
            expect_json=False,
            stream=True,
        )
        chunks: list[bytes] = []
        size = 0
        for chunk in resp.iter_content(chunk_size=64 * 1024):
            if not chunk:
                continue
            size += len(chunk)
            if size > max_bytes:
                resp.close()
                raise ValueError(
                    f"file {file_name!r} exceeds max_pdf_bytes ({max_bytes})"
                )
            chunks.append(chunk)
        body = b"".join(chunks)
        if not body.startswith(b"%PDF"):
            head = body[:120].decode("utf-8", "replace")
            raise ValueError(
                f"download for {file_name!r} is not a PDF (starts with {head!r})"
            )
        return body
