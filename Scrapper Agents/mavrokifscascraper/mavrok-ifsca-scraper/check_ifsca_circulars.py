#!/usr/bin/env python3
"""
Daily change-detection check for the IFSCA Circular section.

Runs the circular-only, no-PDF, dry-run scrape, diffs it against the last
saved baseline by (external_id -> content_hash), prints a summary, and (if
there were no errors) promotes the new snapshot to be the baseline for next
time.

Exit code 0 always (errors are reported in the summary, not via exit code),
except a hard failure to run the scraper itself, which exits 1 and leaves
the baseline untouched.
"""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
STATE_DIR = HERE / "state"
BASELINE = STATE_DIR / "circular_baseline.json"
LATEST = STATE_DIR / "circular_latest.json"


def load(path: Path) -> dict[str, dict]:
    if not path.exists():
        return {}
    with open(path, "r", encoding="utf-8") as fh:
        rows = json.load(fh)
    return {row["external_id"]: row for row in rows}


def main() -> int:
    STATE_DIR.mkdir(exist_ok=True)

    result = subprocess.run(
        [sys.executable, str(HERE / "run_ifsca.py"),
         "--sections", "circular", "--no-pdfs", "--dry-run",
         "--out", str(LATEST)],
        cwd=HERE, capture_output=True, text=True,
    )
    if result.returncode != 0:
        print("SCRAPE FAILED")
        print(result.stdout[-2000:])
        print(result.stderr[-2000:])
        return 1

    before = load(BASELINE)
    after = load(LATEST)

    new_ids = after.keys() - before.keys()
    changed_ids = {
        eid for eid in (after.keys() & before.keys())
        if after[eid]["content_hash"] != before[eid]["content_hash"]
    }

    if not new_ids and not changed_ids:
        print("NO_CHANGES")
    else:
        print(f"CHANGES_FOUND new={len(new_ids)} changed={len(changed_ids)}")
        for eid in sorted(new_ids, key=lambda e: after[e].get("document_date") or ""):
            row = after[eid]
            print(f"  NEW: {row.get('document_date')} | {row.get('title')} "
                  f"| {row.get('issuing_authority') or 'unknown authority'} | {row.get('source_url')}")
        for eid in sorted(changed_ids):
            row = after[eid]
            print(f"  CHANGED: {row.get('document_date')} | {row.get('title')} | {row.get('source_url')}")

    # promote latest -> baseline for next run
    LATEST.replace(BASELINE)
    return 0


if __name__ == "__main__":
    sys.exit(main())
