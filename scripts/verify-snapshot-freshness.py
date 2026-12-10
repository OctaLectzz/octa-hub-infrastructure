import hashlib
import os
import sqlite3
import sys
import tarfile
import time
from pathlib import Path

HOME = Path("/opt/octa/data/hermes")
DEST = Path("/opt/octa/backups/pre-hermes-v1.0.0")
stage = DEST / "verify-stage"
if stage.exists():
    shutil_rm = __import__("shutil").rmtree(stage)
stage.mkdir(parents=True, mode=0o700)


def counts(p):
    con = sqlite3.connect(f"file:{p}?mode=ro", uri=True, timeout=90)
    try:
        tables = [r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")]
        out = {}
        for t in tables:
            try:
                out[t] = con.execute(f'SELECT count(*) FROM "{t}"').fetchone()[0]
            except sqlite3.DatabaseError:
                pass
        return out
    finally:
        con.close()


# 1. In-place / restore DB snapshot must not lag the live DB
live_c, snap_c = counts(HOME / "state.db"), counts(DEST / "home.state.db")
missing = [t for t, n in live_c.items() if snap_c.get(t, -1) < n and n > 0]
print(f"home.state.db tables live={len(live_c)} snap={len(snap_c)} regressed_tables={len(missing)}")
for t in missing[:10]:
    print(f"  regressed {t}: live={live_c[t]} snap={snap_c.get(t)}")

# 2. Archived .env key coverage vs live .env (names only, never values)
env_text = (HOME / ".env").read_text(encoding="utf-8", errors="ignore")
archived_env = ""
with tarfile.open(DEST / "hermes-config-pre-v1.0.0.tar.gz", "r:gz") as tf:
    try:
        tf.extract(tf.getmember(".env"), path=str(stage))
        os.chmod(stage / ".env", 0o600)
        archived_env = (stage / ".env").read_text(encoding="utf-8", errors="ignore")
        print("archived_env_present=yes")
    except KeyError:
        print("archived_env_present=no")


def key_names(text):
    return sorted({l.split("=", 1)[0].strip() for l in text.splitlines()
                   if "=" in l and not l.strip().startswith("#")})


live_keys, arch_keys = key_names(env_text), key_names(archived_env)
print(f"live_env_keys={len(live_keys)} archived_env_keys={len(arch_keys)} "
      f"missing_in_archive={sorted(set(live_keys) - set(arch_keys))}")

# 3. Profile DB freshness vs live peers
regressions = 0
for snap_file in sorted(DEST.glob("*.state.db")):
    name = snap_file.name.replace(".state.db", "")
    if name == "home":
        continue
    live_db = HOME / "profiles" / name / "state.db"
    if not live_db.is_file():
        continue
    try:
        a, b = counts(live_db), counts(snap_file)
    except sqlite3.DatabaseError as e:
        print(f"{name}: compare_error {e}")
        continue
    reg = [t for t, n in a.items() if b.get(t, -1) < n and n > 0]
    if reg:
        regressions += 1
        print(f"{name}: regressed_tables={reg[:5]} e.g. {[(t, a[t], b.get(t)) for t in reg[:3]]}")
print(f"profiles_with_regression={regressions}")

__import__("shutil").rmtree(stage, ignore_errors=True)
verdict = "PASSED" if not missing and regressions == 0 else "FAILED — snapshot lags live state"
print(f"\nGATE: {verdict}")
sys.exit(0 if not missing and regressions == 0 else 1)

