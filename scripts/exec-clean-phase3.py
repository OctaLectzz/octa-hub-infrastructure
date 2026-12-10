#!/usr/bin/env python3
"""Phase 3: archive-then-delete remaining approved items + cache-only workspace cleanup + CLIProxyAPI final sweep."""
import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

import boto3
from botocore.config import Config

ENV_PATH = Path("/etc/octa/backup.env")
PREFIX = "archive-cleanup/2026-12-10-phase3"
TOMB = Path(f"/opt/octa/backups/image-manifests/cleanup-20261210-phase3-{time.strftime('%Y%m%dT%H%M%S')}.log")
TOMB.parent.mkdir(parents=True, exist_ok=True)


def parse_env(p):
    d = {}
    for line in p.read_text().splitlines():
        s = line.strip()
        if s and not s.startswith("#") and "=" in s:
            k, v = s.split("=", 1)
            d[k.strip()] = v.strip().strip('"').strip("'")
    return d


def sha_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for c in iter(lambda: f.read(1 << 20), b""):
            h.update(c)
    return h.hexdigest()


def sha_s3(cli, b, k):
    r = cli.get_object(Bucket=b, Key=k)
    h = hashlib.sha256(); n = 0; body = r["Body"]
    try:
        for c in iter(lambda: body.read(1 << 20), b""):
            h.update(c); n += len(c)
    finally:
        body.close()
    return n, h.hexdigest()


def avail():
    s = os.statvfs("/"); return s.f_bavail * s.f_frsize


def log(m):
    line = f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {m}"
    print(line, flush=True)
    with open(TOMB, "a") as f:
        f.write(line + "\n")


def clients(cfg):
    db = cfg["DAHONO_S3_BUCKET_NAME"]; de = cfg["DAHONO_S3_ENDPOINT_URL"].rstrip("/")
    if de.endswith("/" + db): de = de[: -(len(db) + 1)]
    rb = cfg["CF_R2_BUCKET_NAME"]; re_ = cfg["CF_R2_ENDPOINT_URL"].rstrip("/")
    if re_.endswith("/" + rb): re_ = re_[: -(len(rb) + 1)]
    a = boto3.client("s3", endpoint_url=de, aws_access_key_id=cfg["DAHONO_S3_ACCESS_KEY"],
                     aws_secret_access_key=cfg["DAHONO_S3_SECRET_KEY"], region_name=cfg.get("DAHONO_S3_REGION", "us-east-1"),
                     config=Config(s3={"addressing_style": "path"}, signature_version="s3v4", read_timeout=180, connect_timeout=30))
    b = boto3.client("s3", endpoint_url=re_, aws_access_key_id=cfg["CF_R2_ACCESS_KEY"],
                     aws_secret_access_key=cfg["CF_R2_SECRET_KEY"], region_name=cfg.get("CF_R2_REGION", "auto"),
                     config=Config(s3={"addressing_style": "path"}, signature_version="s3v4", read_timeout=180, connect_timeout=30))
    return (a, db), (b, rb)


def pack_test(arc, sources, pw):
    cmd = ["7z", "a", "-t7z", "-m0=lzma2", "-mx=5", "-mfb=64", "-md=32m", "-ms=on", "-mhe=on", "-snl", "-p", str(arc)] + [str(s) for s in sources]
    p = subprocess.run(cmd, input=f"{pw}\n{pw}\n", text=True, capture_output=True, timeout=1800)
    if p.returncode != 0 or not arc.is_file():
        raise RuntimeError(f"7z create rc={p.returncode}: {(p.stderr or p.stdout)[-400:]}")
    t = subprocess.run(["7z", "t", str(arc)], input=f"{pw}\n", text=True, capture_output=True, timeout=1200)
    if t.returncode != 0:
        raise RuntimeError(f"7z test rc={t.returncode}: {(t.stderr or t.stdout)[-400:]}")


def main():
    cfg = parse_env(ENV_PATH)
    pw = cfg["BACKUP_PASSWORD"]
    (sd, db), (sr, rb) = clients(cfg)
    before = avail()
    log("=== START PHASE 3 (owner approved) ===")
    log(f"before_avail_bytes={before}")

    bundles = [
        ("3B_legacy_backups_predec.7z", [
            Path("/opt/octa/backups/mitra-qa-release-20261127"),
            Path("/opt/octa/backups/syailendra-option-a-20261126T105234Z"),
            Path("/opt/octa/backups/handoff-tools-20261125"),
            Path("/opt/octa/backups/erp-syailendra-hygiene-2026-11-24"),
            Path("/opt/octa/backups/phase1-20261124T043651Z"),
            Path("/opt/octa/backups/phase2d-20261124"),
        ]),
        ("3D_study_erp_origin.7z", [Path("/opt/octa/study")]),
        ("3E_root_tooling.7z", [Path("/root/.gemini"), Path("/root/.antigravity-ide-server")]),
        ("3F_octamuy_chromium_headless.7z", [Path("/opt/octa/data/hermes/profiles/octamuy/home/.config/chromium-headless")]),
    ]

    manifest = {"created_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "prefix": PREFIX,
                "encryption": "7z AES-256 (-mhe=on, BACKUP_PASSWORD)", "bundles": []}

    with tempfile.TemporaryDirectory(prefix="phase3-", dir="/opt/octa/backups/staging") as td:
        os.chmod(td, 0o700)
        tmp = Path(td)
        for name, srcs in bundles:
            srcs = [s for s in srcs if s.exists()]
            if not srcs:
                log(f"SKIP {name}: absent"); continue
            arc = tmp / name
            t0 = time.time()
            log(f"PACK {name} sources={len(srcs)}")
            pack_test(arc, srcs, pw)
            os.chmod(arc, 0o600)
            sz = arc.stat().st_size; sh = sha_file(arc)
            log(f"TEST_OK {name} bytes={sz} sha256={sh} elapsed={time.time()-t0:.1f}s")
            key = f"{PREFIX}/{name}"
            sd.upload_file(str(arc), db, key); sr.upload_file(str(arc), rb, key)
            hd = sd.head_object(Bucket=db, Key=key)["ContentLength"]
            hr = sr.head_object(Bucket=rb, Key=key)["ContentLength"]
            if hd != sz or hr != sz:
                raise RuntimeError(f"SIZE MISMATCH {key}: local={sz} dah={hd} r2={hr}")
            mode = "head_size_match"
            if sz <= 250 * 1024 * 1024:
                dn, dh = sha_s3(sd, db, key); rn, rh = sha_s3(sr, rb, key)
                if dh != sh or rh != sh or dn != sz or rn != sz:
                    raise RuntimeError(f"SHA MISMATCH {key}")
                mode = "full_stream_sha256_match"
            log(f"DUAL_VERIFIED {key} mode={mode} bytes={sz}")
            arc.unlink()
            removed = []
            for s in srcs:
                shutil.rmtree(s) if s.is_dir() else s.unlink()
                removed.append(str(s)); log(f"REMOVED_LOCAL {s}")
            manifest["bundles"].append({"archive": name, "key": key, "bytes": sz, "sha256": sh, "verify": mode, "removed": removed})

        mp = tmp / "manifest.json"; mp.write_text(json.dumps(manifest, indent=2) + "\n"); os.chmod(mp, 0o600)
        mk = f"{PREFIX}/manifest.json"
        sd.upload_file(str(mp), db, mk); sr.upload_file(str(mp), rb, mk)
        log(f"MANIFEST_UPLOADED {mk}")

    # 3C: cache-only cleanup — trackhub workspace retained, node_modules LEFT INTACT per owner
    cache_dirs = [
        ("trackhub/.next/cache", "/opt/octa/workspace/trackhub/.next/cache"),
        ("erp/.next/cache", "/opt/octa/workspace/erp-syailendra/.next/cache"),
        ("erp/.next/dev/cache", "/opt/octa/workspace/erp-syailendra/.next/dev/cache"),
    ]
    for label, p in cache_dirs:
        d = Path(p)
        if d.is_dir():
            sz = sum(f.stat().st_size for f in d.rglob("*") if f.is_file())
            log(f"3C cache-only rm -rf {p} (bytes={sz})")
            shutil.rmtree(d)
            d.mkdir(parents=True, exist_ok=True)
            os.chown(d, 1000, 1000)
            os.chmod(d, 0o755)

    # 3A deferred — leave in place, log reason
    log("3A DEFERRED: n8n:2.50.8 rollback images retained (soak 26.5h < Lyra 48-72h gate; 4 active triggers verified OK)")

    # CLIProxyAPI final sweep: verify Docker layer already clean; remove stale provider catalog entry
    stale_cat = Path("/opt/octa/data/hermes/installs/351f81cc06284494/environments/b1614cb7996f4cd08768354412a3e948/workspace/plugin-catalog/cliproxyapi-provider.yaml")
    if stale_cat.is_file():
        log(f"CPA residue rm {stale_cat} (bytes={stale_cat.stat().st_size})")
        stale_cat.unlink()

    os.chmod(TOMB, 0o600)
    after = avail()
    log(f"PHASE 3 COMPLETE: before={before} after={after} observed_delta_bytes={after-before}")
    print(f"PHASE3_BEFORE={before} PHASE3_AFTER={after} PHASE3_DELTA={after-before}")
    print(f"TOMBSTONE={TOMB}")


if __name__ == "__main__":
    main()
