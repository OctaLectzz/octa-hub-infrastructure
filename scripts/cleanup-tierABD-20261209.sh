#!/usr/bin/env bash
# Approved cleanup Tier A + B + D on octa-host (2026-12-09).
# Fail-closed checks, zero-ref image verification, no broad prune, tombstone manifest.
set -euo pipefail

TS=$(TZ=Asia/Jakarta date +%Y%m%dT%H%M%S)
MANIFEST_DIR="/opt/octa/backups/image-manifests"
mkdir -p "$MANIFEST_DIR"
chmod 700 "$MANIFEST_DIR"
TOMB="$MANIFEST_DIR/cleanup-20261209-tierABD-$TS.log"

log() { printf '[%s] %s\n' "$(TZ=Asia/Jakarta date '+%F %T %Z')" "$*" | tee -a "$TOMB"; }

df -B1 / > /tmp/df_before_abd.txt
AVAIL_BEFORE=$(awk 'NR==2{print $4}' /tmp/df_before_abd.txt)
log "START Tier A+B+D cleanup | df_avail_before=$AVAIL_BEFORE"

# --- Pre-check: BrowserMetrics open FD/mmap must be 0 ---
BM_DIR="/opt/octa/data/hermes/.config/chromium/BrowserMetrics"
test -d "$BM_DIR" || { log "FAIL BrowserMetrics dir missing"; exit 11; }
BM_REFS=$(python3 - "$BM_DIR" <<'PY'
import os, sys
target = "BrowserMetrics"
hits = 0
for pid in os.listdir("/proc"):
    if not pid.isdigit(): continue
    for sub in ("fd",):
        d = f"/proc/{pid}/{sub}"
        try:
            for f in os.listdir(d):
                if target in os.readlink(f"{d}/{f}"): hits += 1
        except Exception: pass
    try:
        for line in open(f"/proc/{pid}/maps"):
            if target in line: hits += 1
    except Exception: pass
print(hits)
PY
)
if [ "$BM_REFS" != "0" ]; then
  log "ABORT BrowserMetrics open FD/mmap refs=$BM_REFS"; exit 12
fi
log "OK BrowserMetrics open_refs=0"

# --- Pre-check: FB browser profile keepers & zero open handles in Cache/Code Cache ---
FB_DEF="/opt/octa/data/hermes/profiles/octagrowth/cache/fb_browser_profile/Default"
for k in "Cookies" "Login Data" "Preferences"; do
  test -e "$FB_DEF/$k" || { log "ABORT missing keeper $FB_DEF/$k"; exit 13; }
done
FB_REFS=$(python3 - <<'PY'
import os
hits = 0
for pid in os.listdir("/proc"):
    if not pid.isdigit(): continue
    for sub in ("fd",):
        d = f"/proc/{pid}/{sub}"
        try:
            for f in os.listdir(d):
                t = os.readlink(f"{d}/{f}")
                if "fb_browser_profile/Default/Cache" in t or "fb_browser_profile/Default/Code Cache" in t:
                    hits += 1
        except Exception: pass
    try:
        for line in open(f"/proc/{pid}/maps"):
            if "fb_browser_profile/Default/Cache" in line or "fb_browser_profile/Default/Code Cache" in line:
                hits += 1
    except Exception: pass
print(hits)
PY
)
if [ "$FB_REFS" != "0" ]; then
  log "ABORT fb_browser_profile Cache open_refs=$FB_REFS"; exit 14
fi
log "OK fb_browser_profile keepers present & cache open_refs=0"

# --- Pre-check Tier B images: zero container refs ---
IMGS=(
  "devlikeapro/waha:noweb-2026.10.1"
  "devlikeapro/waha:rollback-noweb-2026.10.1"
  "codercom/code-server:4.146.0"
  "codercom/code-server:rollback-4.146.0"
  "alpine:3.20"
)
for ref in "${IMGS[@]}"; do
  id=$(docker image inspect "$ref" --format '{{.Id}}' 2>/dev/null || true)
  test -n "$id" || { log "FAIL image missing: $ref"; exit 15; }
  refs=$(docker ps -aq --no-trunc --filter "ancestor=$id")
  if [ -n "$refs" ]; then
    log "ABORT image $ref ($id) still referenced by: $refs"; exit 16
  fi
  log "OK image 0 refs: $ref (${id:0:19})"
done

# --- Execute Tier A ---
BM_BYTES=$(du -x -B1 -s "$BM_DIR" | awk '{print $1}')
BM_CNT=$(find "$BM_DIR" -maxdepth 1 -type f | wc -l)
find "$BM_DIR" -mindepth 1 -maxdepth 1 -type f -delete
log "Tier A BrowserMetrics: deleted $BM_CNT files ($BM_BYTES bytes)"

for sub in "Cache" "Code Cache"; do
  p="$FB_DEF/$sub"
  sz=$(du -x -B1 -s "$p" | awk '{print $1}')
  rm -rf "$p"
  install -d -m 700 -o 10000 -g 10000 "$p"
  log "Tier A fb_browser_profile/Default/$sub: cleared & recreated ($sz bytes)"
done

# Confirm keepers still intact
for k in "Cookies" "Login Data" "Preferences"; do
  test -s "$FB_DEF/$k" || { log "FAIL keeper missing/empty post-clear: $k"; exit 17; }
done
log "OK fb_browser_profile keepers verified intact"

HERMES_CACHES=(
  "/opt/octa/data/hermes/home/.cache"
  "/opt/octa/data/hermes/home/.npm"
  "/opt/octa/data/hermes/.npm"
  "/opt/octa/data/hermes/.cache/uv"
  "/opt/octa/data/hermes/.cache/hermes-pycache"
)
for p in "${HERMES_CACHES[@]}"; do
  if [ -d "$p" ]; then
    sz=$(du -x -B1 -s "$p" | awk '{print $1}')
    owner=$(stat -c '%u:%g' "$p")
    mode=$(stat -c '%a' "$p")
    rm -rf "$p"
    install -d -m "$mode" -o "${owner%:*}" -g "${owner#*:}" "$p"
    log "Tier A cache $p: cleared & recreated ($sz bytes)"
  fi
done

# --- Execute Tier B (explicit docker rmi, no -f) ---
for ref in "${IMGS[@]}"; do
  docker rmi "$ref" | tee -a "$TOMB"
done
log "Tier B images removed"

# --- Execute Tier D (system caches/logs) ---
APT_SZ=$(du -x -B1 -s /var/cache/apt/archives | awk '{print $1}')
apt-get clean
log "Tier D apt-get clean ($APT_SZ bytes archives dir)"

J_BEFORE=$(du -x -B1 -s /var/log/journal | awk '{print $1}')
journalctl --vacuum-size=50M 2>&1 | tee -a "$TOMB"
J_AFTER=$(du -x -B1 -s /var/log/journal | awk '{print $1}')
log "Tier D journal vacuumed: $J_BEFORE -> $J_AFTER bytes"

if [ -f /var/log/btmp.1 ]; then
  BT_SZ=$(stat -c %s /var/log/btmp.1)
  rm -f /var/log/btmp.1
  log "Tier D removed /var/log/btmp.1 ($BT_SZ bytes)"
fi

chmod 600 "$TOMB"

df -B1 / > /tmp/df_after_abd.txt
AVAIL_AFTER=$(awk 'NR==2{print $4}' /tmp/df_after_abd.txt)
DELTA=$((AVAIL_AFTER - AVAIL_BEFORE))
log "END Tier A+B+D | df_avail_after=$AVAIL_AFTER delta_bytes=$DELTA"
python3 - "$AVAIL_BEFORE" "$AVAIL_AFTER" <<'PY'
import sys
b, a = int(sys.argv[1]), int(sys.argv[2])
print(f"observed_avail_before = {b} B ({b/1073741824:.2f} GiB)")
print(f"observed_avail_after  = {a} B ({a/1073741824:.2f} GiB)")
print(f"observed_reclaimed    = {a-b} B ({(a-b)/1073741824:.2f} GiB / {(a-b)/1048576:.1f} MiB)")
PY
rm -f /tmp/df_before_abd.txt /tmp/df_after_abd.txt
df -h /
docker ps --format '{{.Names}}\t{{.Image}}\t{{.Status}}' | sort
