#!/usr/bin/env bash
# Phase 1 ratified storage cleanup on octa-host (VM 238).
# Fail-closed per item; records tombstone manifest; measures exact df -B1 / delta.
set -euo pipefail

TS=$(TZ=Asia/Jakarta date +%Y%m%dT%H%M%S)
TOMB="/opt/octa/backups/image-manifests/cleanup-20261210-phase1-${TS}.log"
mkdir -p /opt/octa/backups/image-manifests
chmod 700 /opt/octa/backups/image-manifests

log() { printf '[%s] %s\n' "$(TZ=Asia/Jakarta date '+%F %T %Z')" "$*" | tee -a "$TOMB"; }

BEFORE_BYTES=$(df -B1 --output=avail / | tail -1 | tr -d ' ')
log "=== START PHASE 1 CLEANUP (owner approved 2026-12-10) ==="
log "df_before: $(df -B1 / | tail -1)"

# 1A: 3 anonymous PG18 rehearsal volumes (octauto ratified, 0 container refs)
VOLS=(
  "8d4ec3e2e5e3490ca8ff3ac7becec46aaabe2060f674e79fccd1c34017d301ba"
  "ced4e02fe3fae0a871e3e1f0a5959af545dbaf0f6dd7974c8cbd9982fc993e3a"
  "e3c57ccc9baf6d103e21e9048e8ca9b5c9ce452f50bea21c19b62ba923d8ca95"
)
# Guard: confirm live PGDATA is bind-mounted at /opt/octa/data/n8n-postgres
PG_MNT=$(docker inspect n8n-postgres --format '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql/data"}}{{.Source}}{{end}}{{end}}')
if [ "$PG_MNT" != "/opt/octa/data/n8n-postgres" ]; then
  log "ABORT 1A: unexpected n8n-postgres mount=$PG_MNT"; exit 10
fi
for v in "${VOLS[@]}"; do
  if docker volume inspect "$v" >/dev/null 2>&1; then
    refs=$(docker ps -a --filter "volume=$v" --format '{{.Names}}')
    if [ -n "$refs" ]; then
      log "ABORT 1A: volume $v referenced by [$refs]"; exit 11
    fi
    sz=$(du -x -B1 -s "/var/lib/docker/volumes/$v/_data" 2>/dev/null | cut -f1 || echo 0)
    log "1A docker volume rm $v (bytes=$sz)"
    docker volume rm "$v" >> "$TOMB" 2>&1
  else
    log "1A SKIP already absent: $v"
  fi
done

# 1B: n8n rollback-2.48.8 + runners rollback-2.48.8 (octauto ratified, 0 container refs)
for img in "docker.n8n.io/n8nio/n8n:rollback-2.48.8" "n8nio/runners:rollback-2.48.8"; do
  if docker image inspect "$img" >/dev/null 2>&1; then
    id=$(docker image inspect "$img" --format '{{.Id}}')
    refs=$(docker ps -a --no-trunc --filter "ancestor=$id" --format '{{.Names}}')
    if [ -n "$refs" ]; then
      log "ABORT 1B: image $img ($id) referenced by [$refs]"; exit 12
    fi
    log "1B docker image rm $img ($id)"
    docker image rm "$img" >> "$TOMB" 2>&1
  else
    log "1B SKIP already absent: $img"
  fi
done

# 1C: redundant n8n_pre_2.50.8.dump (guard: n8n_pre_3.5.4.dump exists & PGDMP)
KEEP_DUMP="/opt/octa/backups/upgrade-20261209/n8n-pre-3.5.4/n8n_pre_3.5.4.dump"
DEL_DUMP="/opt/octa/backups/upgrade-20261209/n8n-pre-2.50.8/n8n_pre_2.50.8.dump"
[ -s "$KEEP_DUMP" ] || { log "ABORT 1C: keeper missing $KEEP_DUMP"; exit 13; }
head -c 5 "$KEEP_DUMP" | grep -q '^PGDMP$' || { log "ABORT 1C: keeper invalid PGDMP"; exit 14; }
if [ -f "$DEL_DUMP" ]; then
  log "1C rm $DEL_DUMP (bytes=$(stat -c %s "$DEL_DUMP"))"
  rm -f "$DEL_DUMP"
fi

# 1D: 2 idle v1.0.0 virtualenvs + stale leases (default ratified; guard 0 proc refs & b1614cb7 intact)
KEEP_VENV="/opt/octa/data/hermes/installs/351f81cc06284494/environments/b1614cb7996f4cd08768354412a3e948"
[ -d "$KEEP_VENV" ] || { log "ABORT 1D: active venv missing"; exit 15; }
for envid in "25c616d4692a4a988157575dc09790ba" "82688ad359b149b59a8aa801420e097e"; do
  target="/opt/octa/data/hermes/installs/351f81cc06284494/environments/$envid"
  lease="/opt/octa/data/hermes/installs/351f81cc06284494/leases/environments/$envid"
  if [ -d "$target" ]; then
    ref_cnt=$(python3 -c '
import os, sys
root=sys.argv[1]; c=0
for pid in os.listdir("/proc"):
    if not pid.isdigit(): continue
    try:
        if root in open(f"/proc/{pid}/maps", errors="ignore").read(): c+=1
    except Exception: pass
print(c)
' "$target")
    if [ "$ref_cnt" != "0" ]; then
      log "ABORT 1D: $target referenced by $ref_cnt processes"; exit 16
    fi
    sz=$(du -x -B1 -s "$target" | cut -f1)
    log "1D rm -rf $target (bytes=$sz)"
    rm -rf "$target"
    if [ -d "$lease" ]; then
      log "1D rm -rf stale lease $lease"
      rm -rf "$lease"
    fi
  fi
done

# 1E: 2 old Hermes state-snapshots (guard: pre-hermes-v1.0.0 & 20261124-pre-v0.23.3-cutover intact)
[ -f "/opt/octa/backups/pre-hermes-v1.0.0/SHA256SUMS" ] || { log "ABORT 1E: pre-hermes-v1.0.0 missing"; exit 17; }
[ -d "/opt/octa/data/hermes/state-snapshots/20261124-232419-pre-v0.23.3-cutover" ] || { log "ABORT 1E: cutover snapshot missing"; exit 18; }
for snap in "20261112-023142-pre-v0.23.1" "20261123-155142-pre-v0.23.3"; do
  p="/opt/octa/data/hermes/state-snapshots/$snap"
  if [ -d "$p" ]; then
    sz=$(du -x -B1 -s "$p" | cut -f1)
    log "1E rm -rf $p (bytes=$sz)"
    rm -rf "$p"
  fi
done

# 1F: BrowserMetrics + ratified profile caches & rotated logs
if [ -x /opt/octa/scripts/prune-browser-metrics.py ]; then
  log "1F running prune-browser-metrics.py"
  python3 /opt/octa/scripts/prune-browser-metrics.py >> "$TOMB" 2>&1 || log "WARN prune-browser-metrics nonzero"
fi

# octagrowth: Cache + Code Cache (guard 0 Chrome on fb_browser_profile, keepers intact)
if pgrep -f "[f]b_browser_profile" >/dev/null 2>&1; then
  log "SKIP 1F octagrowth fb cache: Chrome process active"
else
  for sub in "Cache" "Code Cache"; do
    d="/opt/octa/data/hermes/profiles/octagrowth/cache/fb_browser_profile/Default/$sub"
    if [ -d "$d" ]; then
      sz=$(du -x -B1 -s "$d" | cut -f1)
      log "1F clear+recreate $d (bytes=$sz)"
      rm -rf "$d" && mkdir -p "$d" && chown 10000:10000 "$d" && chmod 755 "$d"
    fi
  done
  # Verify keepers intact
  for k in "Cookies" "Preferences"; do
    [ -e "/opt/octa/data/hermes/profiles/octagrowth/cache/fb_browser_profile/Default/$k" ] || { log "ABORT 1F: octagrowth keeper missing $k"; exit 19; }
  done
fi

# octagrowth lsp/node_modules (keep package*.json)
if [ -d "/opt/octa/data/hermes/profiles/octagrowth/lsp/node_modules" ]; then
  sz=$(du -x -B1 -s "/opt/octa/data/hermes/profiles/octagrowth/lsp/node_modules" | cut -f1)
  log "1F rm -rf octagrowth/lsp/node_modules (bytes=$sz)"
  rm -rf "/opt/octa/data/hermes/profiles/octagrowth/lsp/node_modules"
fi

# Recreate-safe cache directories across ratified profiles
RECREATE_DIRS=(
  "/opt/octa/data/hermes/profiles/octagrowth/home/.npm"
  "/opt/octa/data/hermes/profiles/octagrowth/cache/pruned"
  "/opt/octa/data/hermes/profiles/octamuy/home/.cache/chromium-headless"
  "/opt/octa/data/hermes/profiles/octamuy/home/.npm"
  "/opt/octa/data/hermes/profiles/octamuy/home/.cache/pip"
  "/opt/octa/data/hermes/profiles/octasmart/home/.npm"
  "/opt/octa/data/hermes/profiles/octainfra/cache/pruned"
)
for d in "${RECREATE_DIRS[@]}"; do
  if [ -d "$d" ]; then
    sz=$(du -x -B1 -s "$d" | cut -f1)
    log "1F clear+recreate $d (bytes=$sz)"
    rm -rf "$d" && mkdir -p "$d" && chown 10000:10000 "$d" && chmod 755 "$d"
  fi
done

# Non-recreated ratified dirs/files
for p in \
  "/opt/octa/data/hermes/profiles/octasmart/home/.local/share/uv/python" \
  "/opt/octa/data/hermes/profiles/octainfra/home/google-ai-audit/repo" \
  "/opt/octa/data/hermes/profiles/octauto/models_dev_cache.json"; do
  if [ -e "$p" ]; then
    sz=$(du -x -B1 -s "$p" | cut -f1)
    log "1F rm -rf $p (bytes=$sz)"
    rm -rf "$p"
  fi
done

# Rotated logs (*.log.[0-9]*) older than 3 days for ratified profiles (never touch live logs)
for prof in octagrowth octasmart octauto octainfra; do
  logdir="/opt/octa/data/hermes/profiles/$prof/logs"
  [ -d "$logdir" ] || continue
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    sz=$(stat -c %s "$f")
    log "1F rm rotated log $f (bytes=$sz)"
    rm -f "$f"
  done < <(find "$logdir" -maxdepth 1 -type f \( -name "agent.log.[0-9]*" -o -name "errors.log.[0-9]*" -o -name "gateway.log.[0-9]*" \) -mtime +3)
done

chmod 600 "$TOMB"
AFTER_BYTES=$(df -B1 --output=avail / | tail -1 | tr -d ' ')
DELTA=$((AFTER_BYTES - BEFORE_BYTES))
log "df_after: $(df -B1 / | tail -1)"
log "PHASE 1 COMPLETE: before=$BEFORE_BYTES after=$AFTER_BYTES observed_delta_bytes=$DELTA"
echo "TOMBSTONE=$TOMB"
echo "PHASE1_BEFORE=$BEFORE_BYTES PHASE1_AFTER=$AFTER_BYTES PHASE1_DELTA=$DELTA"
df -h / | tail -1
