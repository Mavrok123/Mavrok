// NSE's public circulars API (https://www.nseindia.com/api/circulars) rejects
// bare requests. It only responds once the caller holds cookies issued by the
// site itself, so every fetch first "visits" the circulars page like a browser
// would, then replays those cookies (plus a matching Referer) against the API.
const CIRCULARS_PAGE_URL = 'https://www.nseindia.com/resources/exchange-communication-circulars';
const CIRCULARS_API_URL = 'https://www.nseindia.com/api/circulars';

const BROWSER_HEADERS = {
  'User-Agent':
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
  Accept: 'text/html,application/xhtml+xml,application/xml;q=0.9,image/webp,*/*;q=0.8',
  'Accept-Language': 'en-US,en;q=0.9',
  Connection: 'keep-alive'
};

function formatNseDate(date) {
  const dd = String(date.getDate()).padStart(2, '0');
  const mm = String(date.getMonth() + 1).padStart(2, '0');
  const yyyy = date.getFullYear();
  return `${dd}-${mm}-${yyyy}`;
}

async function fetchSessionCookies() {
  const res = await fetch(CIRCULARS_PAGE_URL, { headers: BROWSER_HEADERS });
  // Draining the body isn't needed for the cookies, but avoids leaving the
  // connection half-read.
  await res.arrayBuffer();
  const cookies = typeof res.headers.getSetCookie === 'function' ? res.headers.getSetCookie() : [];
  return cookies.map((c) => c.split(';')[0]).join('; ');
}

async function fetchCircularsWithCookies(cookieHeader, fromDate, toDate) {
  const url = `${CIRCULARS_API_URL}?fromDate=${fromDate}&toDate=${toDate}`;
  const res = await fetch(url, {
    headers: {
      ...BROWSER_HEADERS,
      Accept: 'application/json, text/plain, */*',
      Referer: CIRCULARS_PAGE_URL,
      'X-Requested-With': 'XMLHttpRequest',
      Cookie: cookieHeader
    }
  });
  const text = await res.text();
  return JSON.parse(text); // throws on the HTML bot-block page NSE serves when the cookies are stale
}

/**
 * Fetches raw circular entries from NSE for the given date range (Date objects).
 * Returns the array of items as NSE's API shapes them (see circulars.mapper.js
 * for the field meanings) — no filtering or DB writes happen here.
 */
export async function fetchNseCirculars({ fromDate, toDate }) {
  const from = formatNseDate(fromDate);
  const to = formatNseDate(toDate);

  let cookieHeader = await fetchSessionCookies();
  try {
    const payload = await fetchCircularsWithCookies(cookieHeader, from, to);
    return payload.data ?? [];
  } catch {
    // Cookies may have been rejected (bot-block interstitial instead of JSON) — refresh once and retry.
    cookieHeader = await fetchSessionCookies();
    const payload = await fetchCircularsWithCookies(cookieHeader, from, to);
    return payload.data ?? [];
  }
}
