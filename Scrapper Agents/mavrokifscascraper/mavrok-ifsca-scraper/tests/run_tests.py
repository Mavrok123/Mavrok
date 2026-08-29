#!/usr/bin/env python3
"""Minimal test runner (no pytest dependency). Usage: python tests/run_tests.py"""
import os
import sys
import traceback

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import tests.test_parser as suite  # noqa: E402
import tests.test_scraper as suite2  # noqa: E402


def run(modules):
    passed = failed = 0
    for mod in modules:
        for name in sorted(dir(mod)):
            if not name.startswith("test_"):
                continue
            fn = getattr(mod, name)
            if not callable(fn):
                continue
            try:
                fn()
            except Exception:
                failed += 1
                print(f"FAIL {mod.__name__}.{name}")
                traceback.print_exc()
            else:
                passed += 1
                print(f"pass {mod.__name__}.{name}")
    print(f"\n{passed} passed, {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(run([suite, suite2]))
