#!/usr/bin/env python3
"""CLIProxyAPI final purge: archive remaining local evidence offsite (encrypted), then remove locally.
Verifies Docker/runtime layer is already clean before and after.
"""
import hashlib, json, os, shutil, subprocess, tempfile, time
from pathlib import Path
import boto3
from botocore.config import Config

ENV_PATH = Path("/etc/octa/backup.env")
PREFIX = "archive-cleanup/2026-12-10-cliproxyapi"
TOMB = Path(f"/opt/octa/backups/image-manifests/cliproxyapi-final-purge-{time.strftime('%Y%m%dT%H%M%S')}.log")
TOMB.parent.mkdir(parents=True, exist_ok=True)

def parse_env(p):
    d = {}
    for l in p.read_text().splitlines():
        s = l.strip()
        if s and not s.startswith("#") and "=" in s:
            k, v = s.split("=", 1); d[k.strip()] = v.strip().strip('"').strip("'")
    return d

def sha_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for c in iter(lambda: f.read(1 << 20), b""): h.update(c)
    return h.hexdigest()

def sha_s3(c, b, k):
    r = c.get_object(Bucket=b, Key=k); h = hashlib.sha256(); n = 0; body = r["Body"]
    try:
        for ch in iter(lambda: body.read(1 << 20), b""): h.update(ch); n += len(ch)
    finally: body.close()
    return n, h.hexdigest()

def log(m):
    line = f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {m}"
    print(line, flush=True)
    with open(TOMB, "a") as f: f.write(line + "\n")

def sh(cmd):
    return subprocess.run(cmd, shell=True, capture_output=True, text=True).stdout.strip()

def main():
    cfg = parse_env(ENV_PATH); pw = cfg["BACKUP_PASSWORD"]
    db = cfg["DAHONO_S3_BUCKET_NAME"]; de = cfg["DAHONO_S3_ENDPOINT_URL"].rstrip("/")
    if de.endswith("/" + db): de = de[: -(len(db) + 1)]
    rb = cfg["CF_R2_BUCKET_NAME"]; re_ = cfg["CF_R2_ENDPOINT_URL"].rstrip("/")
    if re_.endswith("/" + rb): re_ = re_[: -(len(rb) + 1)]
    sd = boto3.client("s3", endpoint_url=de, aws_access_key_id=cfg["DAHONO_S3_ACCESS_KEY"],
                      aws_secret_access_key=cfg["DAHONO_S3_SECRET_KEY"], region_name=cfg.get("DAHONO_S3_REGION", "us-east-1"),
                      config=Config(s3={"addressing_style": "path"}, signature_version="s3v4", read_timeout=180))
    sr = boto3.client("s3", endpoint_url=re_, aws_access_key_id=cfg["CF_R2_ACCESS_KEY"],
                      aws_secret_access_key=cfg["CF_R2_SECRET_KEY"], region_name=cfg.get("CF_R2_REGION", "auto"),
                      config=Config(s3={"addressing_style": "path"}, signature_version="s3v4", read_timeout=180))

    log("=== CLIPROXYAPI FINAL PURGE START ===")

    # 1) Runtime-layer inventory (read-only) BEFORE
    inv_before = {
        "containers": sh("docker ps -a --format '{{.Names}}|{{.Image}}' | grep -iE 'cliproxy|cli-proxy|cpa' || true"),
        "images": sh("docker images --format '{{.Repository}}:{{.Tag}}' | grep -iE 'cli-proxy|cliproxy' || true"),
        "volumes": sh("docker volume ls --format '{{.Name}}' | grep -iE 'cliproxy|cli-proxy' || true"),
        "networks": sh("docker network ls --format '{{.Name}}' | grep -iE 'cliproxy|cli-proxy' || true"),
        "listen_8317": sh("ss -lntp 'sport = :8317' | tail -n +2 || true"),
    }
    log(f"INVENTORY_BEFORE={json.dumps(inv_before)}")

    sources = [
        Path("/opt/octa/backups/cliproxyapi-decommission-20261209T114019"),
        Path("/opt/octa/scripts/decommission-cliproxyapi.sh"),
        Path("/opt/octa/logs/cliproxyapi-decommission-20261209T114019.log"),
    ]
    sources = [s for s in sources if s.exists()]

    manifest = {"created_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "prefix": PREFIX,
                "purpose": "final purge evidence for decommissioned CLIProxyAPI", "sources": [str(s) for s in sources]}

    if not sources:
        log("Nothing left to archive; runtime layer already clean.")
    else:
        with tempfile.TemporaryDirectory(prefix="cpa-", dir="/opt/octa/backups/staging") as td:
            os.chmod(td, 0o700); tmp = Path(td)
            arc = tmp / "cliproxyapi_decommission_evidence.7z"
            cmd = ["7z", "a", "-t7z", "-m0=lzma2", "-mx=5", "-mfb=64", "-md=32m", "-ms=on", "-mhe=on", "-snl", "-p", str(arc)] + [str(s) for s in sources]
            p = subprocess.run(cmd, input=f"{pw}\n{pw}\n", text=True, capture_output=True, timeout=900)
            if p.returncode != 0 or not arc.is_file():
                raise RuntimeError(f"7z rc={p.returncode}: {(p.stderr or p.stdout)[-300:]}")
            os.chmod(arc, 0o600)
            t = subprocess.run(["7z", "t", str(arc)], input=f"{pw}\n", text=True, capture_output=True, timeout=600)
            if t.returncode != 0: raise RuntimeError("7z test failed")
            sz = arc.stat().st_size; sh_ = sha_file(arc)
            log(f"TEST_OK bytes={sz} sha256={sh_}")
            key = f"{PREFIX}/cliproxyapi_decommission_evidence.7z"
            sd.upload_file(str(arc), db, key); sr.upload_file(str(arc), rb, key)
            hd = sd.head_object(Bucket=db, Key=key)["ContentLength"]; hr = sr.head_object(Bucket=rb, Key=key)["ContentLength"]
            if hd != sz or hr != sz: raise RuntimeError(f"size mismatch {hd} {hr} {sz}")
            dn, dh = sha_s3(sd, db, key); rn, rh = sha_s3(sr, rb, key)
            if dh != sh_ or rh != sh_ or dn != sz or rn != sz: raise RuntimeError("sha mismatch")
            log(f"DUAL_VERIFIED {key} mode=full_stream_sha256_match bytes={sz}")
            arc.unlink()
            removed = []
            for s in sources:
                shutil.rmtree(s) if s.is_dir() else s.unlink()
                removed.append(str(s)); log(f"REMOVED_LOCAL {s}")
            manifest["removed"] = removed; manifest["key"] = key; manifest["bytes"] = sz; manifest["sha256"] = sh_
            mp = tmp / "manifest.json"; mp.write_text(json.dumps(manifest, indent=2) + "\n"); os.chmod(mp, 0o600)
            mk = f"{PREFIX}/manifest.json"
            sd.upload_file(str(mp), db, mk); sr.upload_file(str(mp), rb, mk)
            log(f"MANIFEST_UPLOADED {mk}")

    # 2) Runtime-layer inventory AFTER
    inv_after = {
        "containers": sh("docker ps -a --format '{{.Names}}|{{.Image}}' | grep -iE 'cliproxy|cli-proxy|cpa' || true"),
        "images": sh("docker images --format '{{.Repository}}:{{.Tag}}' | grep -iE 'cli-proxy|cliproxy' || true"),
        "volumes": sh("docker volume ls --format '{{.Name}}' | grep -iE 'cliproxy|cli-proxy' || true"),
        "networks": sh("docker network ls --format '{{.Name}}' | grep -iE 'cliproxy|cli-proxy' || true"),
        "listen_8317": sh("ss -lntp 'sport = :8317' | tail -n +2 || true"),
    }
    log(f"INVENTORY_AFTER={json.dumps(inv_after)}")
    clean = all(not v for v in inv_after.values())
    log(f"RUNTIME_CLEAN={clean}")
    remaining_files = sh("find /opt/octa /root /etc -xdev \\( -iname '*cliproxy*' -o -iname '*cli-proxy*' \\) -not -path '*/obsidian-vault/*' -printf '%p\\n' 2>/dev/null | head -20")
    log(f"REMAINING_FILE_REFERENCES={remaining_files}")
    os.chmod(TOMB, 0o600)
    print(f"CPA_RUNTIME_CLEAN={clean}")
    print(f"TOMBSTONE={TOMB}")

if __name__ == "__main__":
    main()
