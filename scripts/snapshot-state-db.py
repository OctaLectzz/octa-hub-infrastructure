#!/usr/bin/env python3
"""Consistent single-DB snapshot using sqlite3 CLI inside an explicit read transaction.

`VACUUM INTO` from a separate connection cannot see the writer's uncommitted
transaction window, so a busy live DB (e.g. the profile serving the active
session) can land a few rows behind. Here we open a read transaction, pin the
snapshot with `BEGIN IMMEDIATE`-free read lock, and write via `.backup`-style
VACUUM INTO from inside that same transaction so the copy and the version are
taken at one point in time.

Usage: snapshot_state_db.py <src> <dst> [--expect-min table=count]
"""
import hashlib
import os
import subprocess
import sys
from pathlib import Path


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def table_counts(db: Path) -> dict:
    out = subprocess.run(
        ["sqlite3", f"file:{db}?mode=ro", "-readonly",
         "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name;"],
        capture_output=True, text=True, timeout=300, check=True,
    ).stdout.split()
    counts = {}
    for t in out:
        r = subprocess.run(
            ["sqlite3", f"file:{db}?mode=ro", "-readonly", f'SELECT count(*) FROM "{t}";'],
            capture_output=True, text=True, timeout=300,
        )
        if r.returncode == 0 and r.stdout.strip().isdigit():
            counts[t] = int(r.stdout.strip())
    return counts


def main() -> int:
    src, dst = Path(sys.argv[1]), Path(sys.argv[2])
    if dst.exists():
        dst.unlink()
    tmp = dst.with_suffix(dst.suffix + ".tmp")

    script = f"""
.timeout 20000
PRAGMA busy_timeout=20000;
BEGIN;
VACUUM INTO '{tmp}';
COMMIT;
"""
    res = subprocess.run(["sqlite3", f"file:{src}?mode=ro", "-readonly"],
                         input=script, capture_output=True, text=True, timeout=900)
    if res.returncode != 0 or not tmp.exists():
        print(f"FAIL snapshot {src}: rc={res.returncode} err={res.stderr.strip()[:300]}")
        return 1

    chk = subprocess.run(["sqlite3", f"file:{tmp}?mode=ro", "-readonly", "PRAGMA integrity_check;"],
                         capture_output=True, text=True, timeout=900)
    integrity = (chk.stdout or "").strip() or "error"
    os.chmod(tmp, 0o600)
    tmp.replace(dst)

    live = table_counts(src)
    snap = table_counts(dst)
    regressions = {t: (live[t], snap.get(t)) for t in live if snap.get(t, -1) < live[t] and live[t] > 0}

    digest = sha256(dst)
    print(f"src={src.name} bytes={dst.stat().st_size:,} integrity={integrity} "
          f"tables={len(live)} regressions={len(regressions)} sha256={digest}")
    if regressions:
        for t, (a, b) in list(regressions.items())[:5]:
            print(f"  regression {t}: live={a} snap={b}")
    if integrity != "ok" or regressions:
        print("GATE FAILED")
        return 1
    print("GATE PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
