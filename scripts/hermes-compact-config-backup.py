import json
import os
import shutil
import tarfile
import time
from pathlib import Path

HOME = Path("/opt/octa/data/hermes")
DEST = Path("/opt/octa/backups/pre-hermes-v1.0.0")

def size_walk(root):
    total = 0
    for dirpath, _dirnames, filenames in os.walk(root):
        for f in filenames:
            try:
                total += os.lstat(os.path.join(dirpath, f)).st_size
            except OSError:
                pass
    return total

skipped_dirs = {"state-snapshots", "profiles", "obsidian-vault", "backups", "assets", ".cache", "cache", "logs"}

stage = DEST / "config-stage"
if stage.exists():
    shutil.rmtree(stage)
stage.mkdir(parents=True, mode=0o700)

picked = []
for entry in sorted(HOME.iterdir()):
    if entry.name in skipped_dirs:
        continue
    if entry.is_file():
        # skip huge files and sqlite sidecars / databases
        if entry.suffix in {".db", ".db-wal", ".db-shm", ".zip", ".tar", ".gz"}:
            continue
        if entry.stat().st_size > 20 * 1024 * 1024:
            continue
        picked.append(entry)
    elif entry.is_dir() and entry.name in {"cron", "credentials", "skins", "desktop-plugins", "tui-widgets", "mcp-tokens", "pets"}:
        picked.append(entry)

for entry in picked:
    dst = stage / entry.name
    if entry.is_dir():
        shutil.copytree(entry, dst, symlinks=True)
    else:
        shutil.copy2(entry, dst)

archive = DEST / "hermes-config-pre-v1.0.0.tar.gz"
if archive.exists():
    archive.unlink()
with tarfile.open(archive, "w:gz", compresslevel=6) as tf:
    for entry in sorted(stage.iterdir()):
        tf.add(entry, arcname=entry.name)
os.chmod(archive, 0o600)
shutil.rmtree(stage)

print("picked entities:", [p.name for p in picked])
print(f"archive_bytes={archive.stat().st_size:,}")

# Compose stack configs (mode preserved 600)
stack_dst = DEST / "stacks"
stack_dst.mkdir(exist_ok=True)
os.chmod(stack_dst, 0o700)
stack_files = []
for stack in ("hermes", "n8n", "router", "waha", "code-server"):
    src_dir = Path("/opt/octa/stacks") / stack
    if not src_dir.is_dir():
        continue
    for name in (".env", "compose.yaml"):
        src = src_dir / name
        if src.is_file():
            out = stack_dst / f"{stack}.{name.replace('.', '')}"
            shutil.copy2(src, out)
            os.chmod(out, 0o600)
            stack_files.append((str(out), out.stat().st_size))

for path, size in stack_files:
    print(f"stack_file {path} {size}")

df = os.statvfs("/")
free = df.f_bavail * df.f_frsize
print(f"\ndf_free_bytes={free:,} ({free/1024**3:.2f} GiB)")
need = 2_400_000_000
if free < need:
    print(f"GATE_FAILED free space below required headroom {need:,}")
    raise SystemExit(1)
print("GATE PASSED: headroom ok")
