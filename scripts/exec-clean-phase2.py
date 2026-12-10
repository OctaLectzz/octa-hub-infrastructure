#!/usr/bin/env python3
"""Phase 2: Archive-before-delete (AES-256 7z -mhe=on via stdin -> Dual S3/R2 -> Verify -> Remove local).

Reads credentials directly from /etc/octa/backup.env (never prints secrets, never puts password in argv).
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import boto3
from botocore.config import Config

ENV_PATH = Path("/etc/octa/backup.env")
PREFIX = "archive-cleanup/2026-12-10"
TOMB = Path(f"/opt/octa/backups/image-manifests/cleanup-20261210-phase2-{time.strftime('%Y%m%dT%H%M%S')}.log")
TOMB.parent.mkdir(parents=True, exist_ok=True)


def parse_env(path: Path) -> dict:
    env = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        s = line.strip()
        if not s or s.startswith("#") or "=" not in s:
            continue
        k, v = s.split("=", 1)
        env[k.strip()] = v.strip().strip('"').strip("'")
    return env


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def sha256_s3_object(client, bucket: str, key: str) -> tuple[int, str]:
    resp = client.get_object(Bucket=bucket, Key=key)
    h = hashlib.sha256()
    total = 0
    body = resp["Body"]
    try:
        for chunk in iter(lambda: body.read(1024 * 1024), b""):
            h.update(chunk)
            total += len(chunk)
    finally:
        body.close()
    return total, h.hexdigest()


def df_avail() -> int:
    st = os.statvfs("/")
    return st.f_bavail * st.f_frsize


def log(msg: str):
    line = f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {msg}"
    print(line, flush=True)
    with open(TOMB, "a", encoding="utf-8") as f:
        f.write(line + "\n")


def make_clients(cfg: dict):
    dah_bucket = cfg["DAHONO_S3_BUCKET_NAME"]
    dah_ep = cfg["DAHONO_S3_ENDPOINT_URL"].rstrip("/")
    if dah_ep.endswith("/" + dah_bucket):
        dah_ep = dah_ep[: -(len(dah_bucket) + 1)]
    r2_bucket = cfg["CF_R2_BUCKET_NAME"]
    r2_ep = cfg["CF_R2_ENDPOINT_URL"].rstrip("/")
    if r2_ep.endswith("/" + r2_bucket):
        r2_ep = r2_ep[: -(len(r2_bucket) + 1)]

    s3_dah = boto3.client(
        "s3",
        endpoint_url=dah_ep,
        aws_access_key_id=cfg["DAHONO_S3_ACCESS_KEY"],
        aws_secret_access_key=cfg["DAHONO_S3_SECRET_KEY"],
        region_name=cfg.get("DAHONO_S3_REGION", "us-east-1"),
        config=Config(s3={"addressing_style": "path"}, signature_version="s3v4", read_timeout=180, connect_timeout=30),
    )
    s3_r2 = boto3.client(
        "s3",
        endpoint_url=r2_ep,
        aws_access_key_id=cfg["CF_R2_ACCESS_KEY"],
        aws_secret_access_key=cfg["CF_R2_SECRET_KEY"],
        region_name=cfg.get("CF_R2_REGION", "auto"),
        config=Config(s3={"addressing_style": "path"}, signature_version="s3v4", read_timeout=180, connect_timeout=30),
    )
    return (s3_dah, dah_bucket), (s3_r2, r2_bucket)


def create_and_test_7z(archive_path: Path, sources: list[Path], password: str):
    cmd = [
        "7z", "a", "-t7z", "-m0=lzma2", "-mx=5", "-mfb=64", "-md=32m",
        "-ms=on", "-mhe=on", "-p", str(archive_path),
    ] + [str(s) for s in sources]
    p = subprocess.run(
        cmd,
        input=f"{password}\n{password}\n",
        text=True,
        capture_output=True,
        timeout=900,
    )
    if p.returncode != 0 or not archive_path.is_file():
        raise RuntimeError(f"7z create failed rc={p.returncode}: {(p.stderr or p.stdout)[-400:]}")
    # Test archive integrity via stdin prompt (omit -p per 7z 23.01 pitfall!)
    t = subprocess.run(
        ["7z", "t", str(archive_path)],
        input=f"{password}\n",
        text=True,
        capture_output=True,
        timeout=600,
    )
    if t.returncode != 0:
        raise RuntimeError(f"7z test failed rc={t.returncode}: {(t.stderr or t.stdout)[-400:]}")


def main():
    cfg = parse_env(ENV_PATH)
    password = cfg["BACKUP_PASSWORD"]
    (s3_dah, dah_bucket), (s3_r2, r2_bucket) = make_clients(cfg)

    before_avail = df_avail()
    log("=== START PHASE 2: ARCHIVE -> DUAL VERIFY -> DELETE LOCAL ===")
    log(f"before_avail_bytes={before_avail}")

    bundles = [
        (
            "2A_jdmd_ep01.7z",
            [Path("/opt/octa/data/hermes/assets/videos/jdmd_ep01")],
            True,  # size-only remote verify if >300MB, full stream hash if <=300MB
        ),
        (
            "2B_fb_browser_profile_bak_20261122.7z",
            [Path("/opt/octa/data/hermes/profiles/octagrowth/cache/fb_browser_profile_bak_20261122_1106")],
            True,
        ),
        (
            "2C_n8n_pre_change_dump.7z",
            [Path("/opt/octa/backups/upgrade-20261209/n8n_pre_change.dump")],
            True,
        ),
        (
            "2D_octamuy_octasmart_octanpc.7z",
            [
                Path("/opt/octa/data/hermes/profiles/octamuy/the_clockmakers_debt_ep01.mp4"),
                Path("/opt/octa/data/hermes/profiles/octamuy/the_clockmakers_debt_teaser.mp4"),
                Path("/opt/octa/data/hermes/profiles/octasmart/Tugas"),
                Path("/opt/octa/data/hermes/profiles/octanpc/logs/errors.log.1"),
            ],
            True,
        ),
    ]

    manifest = {
        "created_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "prefix": PREFIX,
        "encryption": "7z AES-256 (-mhe=on, same BACKUP_PASSWORD as daily-backup)",
        "bundles": [],
    }

    with tempfile.TemporaryDirectory(prefix="phase2-archive-", dir="/opt/octa/backups/staging") as tmpdir:
        os.chmod(tmpdir, 0o700)
        tmp = Path(tmpdir)

        for name, raw_sources, _ in bundles:
            sources = [s for s in raw_sources if s.exists()]
            if not sources:
                log(f"SKIP {name}: all sources already absent")
                continue

            arc = tmp / name
            t0 = time.time()
            log(f"PACK {name} from {[str(s) for s in sources]}")
            create_and_test_7z(arc, sources, password)
            os.chmod(arc, 0o600)
            arc_size = arc.stat().st_size
            arc_sha = sha256_file(arc)
            log(f"TEST_OK {name} archive_bytes={arc_size} sha256={arc_sha} elapsed={time.time()-t0:.1f}s")

            key = f"{PREFIX}/{name}"
            # Upload to both Dahono S3 and Cloudflare R2
            s3_dah.upload_file(str(arc), dah_bucket, key)
            s3_r2.upload_file(str(arc), r2_bucket, key)

            # Independent verification on BOTH stores
            dah_head = s3_dah.head_object(Bucket=dah_bucket, Key=key)
            r2_head = s3_r2.head_object(Bucket=r2_bucket, Key=key)
            dah_sz = dah_head["ContentLength"]
            r2_sz = r2_head["ContentLength"]
            if dah_sz != arc_size or r2_sz != arc_size:
                raise RuntimeError(f"SIZE MISMATCH {key}: local={arc_size} dahono={dah_sz} r2={r2_sz}")

            verify_mode = "head_size_match"
            if arc_size <= 250 * 1024 * 1024:
                d_tot, d_sha = sha256_s3_object(s3_dah, dah_bucket, key)
                r_tot, r_sha = sha256_s3_object(s3_r2, r2_bucket, key)
                if d_sha != arc_sha or r_sha != arc_sha or d_tot != arc_size or r_tot != arc_size:
                    raise RuntimeError(f"SHA256 MISMATCH {key}: local={arc_sha} dah={d_sha} r2={r_sha}")
                verify_mode = "full_stream_sha256_match"

            log(f"DUAL_VERIFIED {key} mode={verify_mode} bytes={arc_size} sha256={arc_sha[:16]}...")

            # Remove temp archive immediately before deleting source
            arc.unlink()

            # Now remove verified local sources
            removed = []
            for s in sources:
                if s.is_dir():
                    shutil.rmtree(s)
                else:
                    s.unlink()
                removed.append(str(s))
                log(f"REMOVED_LOCAL {s}")

            manifest["bundles"].append({
                "archive": name,
                "key": key,
                "archive_bytes": arc_size,
                "sha256": arc_sha,
                "verify_mode": verify_mode,
                "sources_removed": removed,
            })

        # Upload manifest.json to both stores
        mpath = tmp / "manifest.json"
        mpath.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        os.chmod(mpath, 0o600)
        mkey = f"{PREFIX}/manifest.json"
        s3_dah.upload_file(str(mpath), dah_bucket, mkey)
        s3_r2.upload_file(str(mpath), r2_bucket, mkey)
        log(f"MANIFEST_UPLOADED {mkey} to both Dahono S3 & Cloudflare R2")

    os.chmod(TOMB, 0o600)
    after_avail = df_avail()
    delta = after_avail - before_avail
    log(f"PHASE 2 COMPLETE: before={before_avail} after={after_avail} observed_delta_bytes={delta}")
    print(f"PHASE2_BEFORE={before_avail} PHASE2_AFTER={after_avail} PHASE2_DELTA={delta}")
    print(f"TOMBSTONE={TOMB}")


if __name__ == "__main__":
    main()
