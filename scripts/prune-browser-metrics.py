#!/usr/bin/env python3
"""Prune Chromium BrowserMetrics .pma files that are NOT held open by any process.

Fail-closed: if any .pma file is open (fd or mmap) it is kept.
Rationale: BrowserMetrics is telemetry only; it regrew to 6.0 GB after the
2026-11-27 cleanup. Cookies/Login Data/History are never touched (different dirs).
"""
from __future__ import annotations

import glob
import os
import sys
import time

BM_DIR = "/opt/octa/data/hermes/.config/chromium/BrowserMetrics"
MARKER = "BrowserMetrics"


def open_targets() -> set[str]:
    """Return absolute paths currently referenced by any process (fd or mmap)."""
    held: set[str] = set()
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        fddir = f"/proc/{pid}/fd"
        try:
            for fd in os.listdir(fddir):
                try:
                    t = os.readlink(f"{fddir}/{fd}")
                except OSError:
                    continue
                if MARKER in t:
                    held.add(os.path.abspath(t))
        except (FileNotFoundError, PermissionError, ProcessLookupError):
            pass
        try:
            with open(f"/proc/{pid}/maps", encoding="utf-8", errors="ignore") as fh:
                for line in fh:
                    if MARKER in line:
                        path = line.rstrip("\n").split(" ", 5)[-1].strip()
                        if path.startswith("/"):
                            held.add(os.path.abspath(path))
        except (FileNotFoundError, PermissionError, ProcessLookupError):
            pass
    return held


def main() -> int:
    dry = "--dry-run" in sys.argv
    if not os.path.isdir(BM_DIR):
        print(f"SKIP no-dir {BM_DIR}")
        return 0

    held = open_targets()
    candidates = [p for p in glob.glob(os.path.join(BM_DIR, "*.pma"))]
    deleted = kept = freed = 0
    for path in candidates:
        absp = os.path.abspath(path)
        if absp in held:
            kept += 1
            continue
        try:
            size = os.lstat(path).st_size
        except OSError:
            continue
        if dry:
            freed += size
            deleted += 1
            continue
        try:
            os.unlink(path)
        except OSError as exc:
            print(f"ERR unlink {path}: {exc}")
            continue
        deleted += 1
        freed += size

    mode = "DRY-RUN" if dry else "APPLY"
    print(
        f"{mode} ts={time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} "
        f"deleted={deleted} kept_open={kept} freed_bytes={freed}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
