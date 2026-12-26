#!/usr/bin/env bash
set -uo pipefail
LOG=/opt/octa/logs/hermes-cutover-v1.1.1-$(TZ=Asia/Jakarta date +%Y%m%dT%H%M%S).log
STACK=/opt/octa/stacks/hermes
COMPOSE="$STACK/compose.yaml"
BAK="$STACK/compose.yaml.backup_v1.0.1-desktop"
OLD="nousresearch/hermes-agent:v1.0.1-desktop"
NEW="nousresearch/hermes-agent:v1.1.1-desktop"
GW="/opt/octa/data/hermes/gateway_state.json"
mkdir -p /opt/octa/logs

log() { printf '[%s] %s\n' "$(TZ=Asia/Jakarta date '+%F %T %Z')" "$*" | tee -a "$LOG"; }
notify() {
  python3 - "$1" <<'PY' >> "$LOG" 2>&1
import json, sys, urllib.request
from pathlib import Path
tok = next((l.split("=",1)[1].strip().strip("'\"") for l in Path("/opt/octa/data/hermes/profiles/octainfra/.env").read_text().splitlines() if l.startswith("TELEGRAM_BOT_TOKEN=")), "")
if tok:
    req = urllib.request.Request(f"https://api.telegram.org/bot{tok}/sendMessage", data=json.dumps({"chat_id": 1631717152, "text": sys.argv[1][:3800]}).encode(), headers={"Content-Type": "application/json"})
    urllib.request.urlopen(req, timeout=20).read()
PY
}

# 1. Wait for current turn to finish cleanly
deadline=$(( $(date +%s) + 120 ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  act=$(python3 -c "import json;print(json.load(open('$GW')).get('active_agents',0))" 2>/dev/null || echo 0)
  [ "$act" = "0" ] && break
  sleep 3
done
sleep 15

# 2. Preflight & compose backup
cur=$(docker inspect hermes --format '{{.Config.Image}}' 2>/dev/null || echo missing)
[ "$cur" = "$OLD" ] || { log "ABORT: unexpected image $cur"; exit 10; }
cp -a "$COMPOSE" "$BAK" && chmod 600 "$BAK"

# 3. Stop hermes & quiescent 11-DB snapshot
T0=$(date +%s)
log "Stopping hermes for quiescent snapshot..."
docker stop --time 30 hermes >> "$LOG" 2>&1
if ! python3 /opt/octa/scripts/hermes-snapshot-v111.py /opt/octa/backups/pre-hermes-v1.1.1 >> "$LOG" 2>&1; then
  log "FAIL snapshot; restarting old hermes"
  docker compose -f "$COMPOSE" up -d --no-deps hermes >> "$LOG" 2>&1
  notify "🚨 Cutover Hermes v1.1.1 DIBATALKAN: snapshot gagal. Container tetap di v1.0.1-desktop."
  exit 30
fi

# 4. Patch compose & recreate
python3 -c "from pathlib import Path; p=Path('$COMPOSE'); s=p.read_text(); assert s.count('image: $OLD')==1; p.write_text(s.replace('image: $OLD','image: $NEW',1))" >> "$LOG" 2>&1
cd "$STACK" && docker compose config -q >> "$LOG" 2>&1
docker compose up -d --no-deps hermes >> "$LOG" 2>&1 || true

# 5. Watchdog 720s
deadline=$(( $(date +%s) + 720 ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  c9=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:9119/ || echo 000)
  c8=$(docker exec hermes curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8642/health </dev/null 2>/dev/null || echo 000)
  ver=$(docker exec --user hermes hermes /opt/hermes/bin/hermes --version </dev/null 2>/dev/null | awk 'NR==1{print}' || true)
  tg=$(python3 -c "import json;d=json.load(open('$GW'));print('ok' if str(d.get('code_version','')).startswith('1.1.1') and d.get('platforms',{}).get('octainfra:telegram',{}).get('state')=='connected' else 'wait')" 2>/dev/null || echo wait)
  if { [ "$c9" = "200" ] || [ "$c9" = "302" ]; } && [ "$c8" = "200" ] && [[ "$ver" == *v1.1.1* ]] && [ "$tg" = "ok" ]; then
    DT=$(( $(date +%s) - T0 ))
    DF=$(df -h / | awk 'NR==2{print $4" free ("$5")"}')
    log "SUCCESS in ${DT}s: ver=[$ver] 9119=$c9 8642=$c8 disk=$DF"
    notify "✅ Gelombang 1 Selesai: Hermes v1.0.1-desktop → v1.1.1-desktop (downtime ${DT}s). Runtime: $ver | 9119=$c9 | 8642=$c8 | tg=connected | Disk: $DF. Lanjut Gelombang 2."
    exit 0
  fi
  sleep 5
done

# 6. Auto-rollback
log "FAIL watchdog 720s; rolling back to $OLD"
docker logs hermes --tail 60 >> "$LOG" 2>&1 || true
cp -a "$BAK" "$COMPOSE"
cd "$STACK" && docker compose up -d --no-deps hermes >> "$LOG" 2>&1 || true
notify "🚨 Cutover Hermes v1.1.1 GAGAL health gate (720s) — Auto-rollback ke v1.0.1-desktop dijalankan. Log: $LOG"
exit 20
