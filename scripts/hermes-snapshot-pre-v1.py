import hashlib
import os
import sqlite3
import sys
import time
from pathlib import Path

HOME = Path("/opt/octa/data/hermes")
DEST = Path("/opt/octa/backups/pre-hermes-v1.0.0")
DEST.mkdir(parents=True, exist_ok=True)
os.chmod(DEST, 0o700)

targets = []
main_db = HOME / "state.db"
if main_db.exists() and main_db.stat().st_size > 0:
    targets.append(("home", main_db))
for p in sorted((HOME / "profiles").iterdir()) if (HOME / "profiles").is_dir() else []:
    db = p / "state.db"
    if db.is_file() and db.stat().st_size > 0:
        targets.append((p.name, db))

print(f"Discovered {len(targets)} non-empty state.db files")
rows = []
failures = []

for name, src in targets:
    dst = DEST / f"{name}.state.db"
    if dst.exists():
        dst.unlink()
    try:
        con = sqlite3.connect(f"file:{src}?mode=ro", uri=True, timeout=30)
        con.execute("VACUUM INTO ?", (str(dst),))
        con.close()
    except Exception as e:
        failures.append((name, str(e)))
        print(f"FAIL vacuum {name}: {e}")
        continue

    try:
        chk = sqlite3.connect(f"file:{dst}?mode=ro", uri=True, timeout=30)
        res = chk.execute("PRAGMA integrity_check").fetchone()[0]
        chk.close()
    except Exception as e:
        res = f"error:{e}"

    size = dst.stat().st_size
    sha = hashlib.sha256()
    with open(dst, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            sha.update(chunk)
    digest = sha.hexdigest()
    os.chmod(dst, 0o600)
    rows.append((name, dst.name, size, digest, res))
    print(f"OK {name:12s} size={size:>12,} integrity={res} sha256={digest[:16]}...")

sums = DEST / "SHA256SUMS"
with open(sums, "w", encoding="utf-8") as fh:
    for name, fname, size, digest, res in rows:
        fh.write(f"{digest}  {fname}\n")
os.chmod(sums, 0o600)

meta = DEST / "MANIFEST.txt"
with open(meta, "w", encoding="utf-8") as fh:
    fh.write(f"pre-hermes-v1.0.0 snapshot\n")
    fh.write(f"created_at={time.strftime('%Y-%m-%dT%H:%M:%S%z')}\n")
    fh.write(f"source_home={HOME}\n")
    fh.write(f"dbs={len(rows)} failures={len(failures)}\n")
    fh.write("method=sqlite VACUUM INTO (read-only source), PRAGMA integrity_check, sha256\n\n")
    for name, fname, size, digest, res in rows:
        fh.write(f"{name}\t{fname}\t{size}\t{res}\t{digest}\n")
os.chmod(meta, 0o600)

total = sum(r[2] for r in rows)
print(f"\nTOTAL bytes={total:,} ({total/1024**2:.1f} MiB) files={len(rows)} failures={len(failures)}")
print(f"SHA256SUMS entries={sum(1 for _ in open(sums))}")

bad = [r for r in rows if r[4] != "ok"]
if bad or failures:
    print("GATE FAILED:", bad, failures)
    sys.exit(1)
print("GATE PASSED: all snapshots integrity=ok")
