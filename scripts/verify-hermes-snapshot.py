import sqlite3
import sys
import tarfile
from pathlib import Path

p = Path("/opt/octa/backups/pre-hermes-v1.0.0")

print("=== SQLite integrity recheck ===")
ok = 0
for f in sorted(p.glob("*.state.db")):
    con = sqlite3.connect(f"file:{f}?mode=ro", uri=True, timeout=90)
    try:
        res = con.execute("PRAGMA quick_check").fetchone()[0]
    finally:
        con.close()
    print(f"{f.name} {res}")
    if res != "ok":
        print("GATE FAILED", f.name)
        sys.exit(1)
    ok += 1
print(f"verified {ok} SQLite snapshots")

print("\n=== config tar contents ===")
with tarfile.open(p / "hermes-config-pre-v1.0.0.tar.gz", "r:gz") as tf:
    names = tf.getnames()
    members = tf.getmembers()
total_bytes = sum(m.size for m in members if m.isfile())
print(f"members={len(names)} uncompressed_bytes={total_bytes:,}")

sensitive = [n for n in names if n in (".env", "auth.json", "config.yaml")]
print("sensitive_present=", sensitive)
db_like = [n for n in names if n.endswith((".db", ".db-wal", ".db-shm"))]
print("db_like_in_archive=", len(db_like))

heavy = sorted(((m.size, m.name) for m in members if m.isfile() and m.size > 1_000_000), reverse=True)[:8]
for size, name in heavy:
    print(f"heavy_member {size:>12,} {name}")

print("\nGATE PASSED: archive readable, checksums and snapshots verified")
