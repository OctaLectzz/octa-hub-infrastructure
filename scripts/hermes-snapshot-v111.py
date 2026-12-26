#!/usr/bin/env python3
"""Snapshot compact Hermes rollback inputs while Hermes container is stopped.

Dynamically backs up all non-empty state.db files (home + all profiles),
root Hermes config/auth/env/profile/skills/plugins/cron/credentials,
and per-profile config/auth/env/SOUL/cron. Verifies PRAGMA quick_check,
table row-count parity, and SHA-256 sums for every artifact.
"""
import hashlib, os, shutil, sqlite3, subprocess, sys, tarfile, time
from pathlib import Path

HOME = Path('/opt/octa/data/hermes')
DEST = Path(sys.argv[1]) if len(sys.argv) > 1 else Path('/opt/octa/backups/pre-hermes-v1.1.1')
DEST.mkdir(parents=True, exist_ok=True)
os.chmod(DEST, 0o700)

state = subprocess.check_output(
    ['docker', 'inspect', 'hermes', '--format', '{{.State.Status}}'],
    text=True, timeout=20
).strip()
if state != 'exited':
    print(f'FAIL hermes must be stopped/exited for quiescent snapshot; state={state}')
    sys.exit(3)

sources = [('home', HOME / 'state.db')]
for d in sorted((HOME / 'profiles').iterdir()):
    p = d / 'state.db'
    if p.is_file() and p.stat().st_size > 0:
        sources.append((d.name, p))
if len(sources) < 10:
    print('FAIL unexpected low db_count=', len(sources))
    sys.exit(4)

rows = []

def row_counts(db):
    c = sqlite3.connect(f'file:{db}?mode=ro', uri=True, timeout=90)
    try:
        ts = [r[0] for r in c.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")]
        return {t: c.execute(f'SELECT count(*) FROM "{t}"').fetchone()[0] for t in ts}
    finally:
        c.close()

def sha(p):
    h = hashlib.sha256()
    with open(p, 'rb') as f:
        for b in iter(lambda: f.read(1024 * 1024), b''):
            h.update(b)
    return h.hexdigest()

for name, src in sources:
    dst = DEST / f'{name}.state.db'
    tmp = DEST / f'.{name}.refresh.tmp'
    tmp.unlink(missing_ok=True)
    a = sqlite3.connect(f'file:{src}?mode=ro', uri=True, timeout=90)
    b = sqlite3.connect(tmp, timeout=90)
    try:
        a.backup(b, pages=8192, sleep=.02)
        b.commit()
    finally:
        b.close()
        a.close()
    c = sqlite3.connect(f'file:{tmp}?mode=ro', uri=True, timeout=90)
    try:
        integrity = c.execute('PRAGMA quick_check').fetchone()[0]
    finally:
        c.close()
    live, copy = row_counts(src), row_counts(tmp)
    reg = {t: (n, copy.get(t)) for t, n in live.items() if copy.get(t, -1) < n}
    if integrity != 'ok' or reg:
        tmp.unlink(missing_ok=True)
        print(f'FAIL {name} integrity={integrity} regressions={list(reg.items())[:3]}')
        sys.exit(10)
    os.chmod(tmp, 0o600)
    os.replace(tmp, dst)
    rows.append((name, dst.name, dst.stat().st_size, sha(dst), len(live)))
    print(f'OK {name:14s} bytes={dst.stat().st_size:>12,} tables={len(live)} integrity=ok sha256={sha(dst)[:16]}...')

for _p in DEST.glob('.*.refresh.tmp*'):
    _p.unlink(missing_ok=True)

stage = DEST / 'config-stage'
if stage.exists():
    shutil.rmtree(stage)
stage.mkdir(mode=0o700)
root_names = ['config.yaml', 'auth.json', '.env', 'SOUL.md', 'cron', 'credentials', 'skills', 'plugins']
for nm in root_names:
    src = HOME / nm
    if src.exists():
        dst = stage / nm
        if src.is_dir():
            shutil.copytree(src, dst, symlinks=True)
        else:
            shutil.copy2(src, dst)

profout = stage / 'profiles'
profout.mkdir(mode=0o700)
profile_items = ['config.yaml', 'auth.json', '.env', 'SOUL.md', 'cron', 'skills', 'plugins']
for prof in sorted((HOME / 'profiles').iterdir()):
    if not prof.is_dir():
        continue
    out = profout / prof.name
    out.mkdir(mode=0o700)
    for nm in profile_items:
        src = prof / nm
        if src.exists():
            dst = out / nm
            if src.is_dir():
                shutil.copytree(src, dst, symlinks=True)
            else:
                shutil.copy2(src, dst)

archive = DEST / f'hermes-config-{DEST.name}.tar.gz'
archive.unlink(missing_ok=True)
with tarfile.open(archive, 'w:gz', compresslevel=6) as tf:
    for p in sorted(stage.iterdir()):
        tf.add(p, arcname=p.name)
os.chmod(archive, 0o600)
shutil.rmtree(stage)

# Verify tar readability
with tarfile.open(archive, 'r:gz') as tf:
    members = tf.getmembers()
if not members:
    print('FAIL empty config archive')
    sys.exit(11)

stackdir = DEST / 'stacks'
stackdir.mkdir(exist_ok=True, mode=0o700)
os.chmod(stackdir, 0o700)
stack_rows = []
for stack in ('hermes', 'n8n', 'router', 'waha', 'code-server'):
    for nm in ('.env', 'compose.yaml'):
        src = Path('/opt/octa/stacks') / stack / nm
        if src.is_file():
            dst = stackdir / f'{stack}.{nm.replace(".", "")}'
            shutil.copy2(src, dst)
            os.chmod(dst, 0o600)
            stack_rows.append((dst.name, dst.stat().st_size, sha(dst)))

arts = sorted(p for p in DEST.rglob('*') if p.is_file() and p.name not in {'SHA256SUMS', 'MANIFEST.txt'})
with open(DEST / 'SHA256SUMS', 'w', encoding='utf-8') as f:
    for p in arts:
        f.write(f'{sha(p)}  {p.relative_to(DEST)}\n')
os.chmod(DEST / 'SHA256SUMS', 0o600)
with open(DEST / 'MANIFEST.txt', 'w', encoding='utf-8') as f:
    f.write(f'{DEST.name} FINAL QUIESCENT SNAPSHOT\n')
    f.write(f'created_at={time.strftime("%Y-%m-%dT%H:%M:%S%z")}\n')
    f.write('source=/opt/octa/data/hermes; container_state=exited\n')
    f.write('method=sqlite online backup while hermes container stopped; quick_check + row counts; SHA-256 all files\n')
    f.write(f'db_count={len(rows)} artifact_count={len(arts)} tar_members={len(members)}\n')
    for name, fn, size, digest, tables in rows:
        f.write(f'db\t{name}\t{fn}\t{size}\tquick_check=ok\ttables={tables}\tsha256={digest}\n')
    for name, size, digest in stack_rows:
        f.write(f'stack\t{name}\t{size}\tsha256={digest}\n')
os.chmod(DEST / 'MANIFEST.txt', 0o600)

print(f'GATE PASSED: {len(rows)}/{len(sources)} DBs final, {len(arts)} files SHA256-covered, tar_members={len(members)}, archive_bytes={archive.stat().st_size:,}')
