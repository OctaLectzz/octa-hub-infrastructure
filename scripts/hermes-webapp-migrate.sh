#!/usr/bin/env bash
# Detached migration runner: Hermes s6 dashboard -> gateway Webapp on port 9119.
# Waits 45s so calling Telegram turn finishes cleanly, recreates hermes, verifies
# Webapp + s6 dashboard down + Telegram connected (watchdog 600s), auto-rolls back on failure.
set -uo pipefail

STACK=/opt/octa/stacks/hermes
COMPOSE="$STACK/compose.yaml"
ROLLBACK_COMPOSE="$STACK/compose.yaml.backup_pre_webapp_20261210"
GW_STATE=/opt/octa/data/hermes/gateway_state.json
TS=$(TZ=Asia/Jakarta date +%Y%m%dT%H%M%S)
LOG=/opt/octa/logs/hermes-webapp-migrate-$TS.log
mkdir -p /opt/octa/logs

log() { printf '[%s] %s\n' "$(TZ=Asia/Jakarta date '+%F %T %Z')" "$*"; }
probe_http() {
  local c
  c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:9119/ 2>/dev/null || true)
  printf '%s' "${c:-000}"
}

notify_tg() {
  local status="$1" detail="$2"
  python3 - "$status" "$detail" "$LOG" <<'PY' 2>&1 | tee -a "$LOG"
import json, sys, time, urllib.request
status, detail, logpath = sys.argv[1:4]
tok = ""
for p in ("/opt/octa/data/hermes/profiles/octainfra/.env", "/opt/octa/data/hermes/.env"):
    try:
        for line in open(p):
            if line.strip().startswith("TELEGRAM_BOT_TOKEN="):
                tok = line.strip().split("=", 1)[1].strip().strip('"').strip("'")
                if tok: break
    except Exception:
        pass
    if tok: break
if not tok:
    print("notify_skip: no token"); sys.exit(0)
now = time.strftime("%d %b %Y, %H:%M WIB", time.localtime(time.time() + 7*3600))
ok = (status == "SUCCESS")
icon = "✅" if ok else "⚠️"
md = (
    f"# {icon} Migrasi Hermes Gateway Webapp (`:9119`) — {status}\n"
    f"*Detached Runner (Watchdog 600 s) & Auto-Rollback | {now}*\n\n"
    f"- Status: =={status}==  \n"
    f"- Detail: `{detail}`  \n"
    f"- Log: `{logpath}`  \n\n"
    f"---\n\n"
    f"> 💡 **Hasil:** {'Gateway Webapp kini melayani https://hermes.octalectzz.my.id pada port 9119 dan s6 dashboard legacy sudah nonaktif.' if ok else 'Migrasi gagal health gate dan sudah di-rollback otomatis ke s6 dashboard.'}"
)
url = f"https://api.telegram.org/bot{tok}/sendRichMessage"
body = json.dumps({"chat_id": 1631717152, "rich_message": {"markdown": md}}).encode()
try:
    req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
    res = json.loads(urllib.request.urlopen(req, timeout=15).read().decode())
    print("notify_ok=", res.get("ok"), "msg_id=", res.get("result", {}).get("message_id"))
except Exception as e:
    print("notify_err=", str(e)[:140])
PY
}

{
  log "START Hermes Webapp migration retry (sleeping 45s for clean Telegram reply delivery)"
  sleep 45

  [ -f "$ROLLBACK_COMPOSE" ] || { log "FAIL rollback compose missing: $ROLLBACK_COMPOSE"; exit 11; }
  cd "$STACK" || exit 12
  docker compose config -q >> "$LOG" 2>&1 || { log "FAIL compose invalid"; exit 13; }

  log "Recreating hermes container with HERMES_DASHBOARD=0 and webapp.enabled=true"
  docker compose up -d --no-deps hermes >> "$LOG" 2>&1 || log "WARN compose up nonzero"

  ok=0
  for i in $(seq 1 120); do
    code=$(probe_http)
    dash=$(docker exec hermes /command/s6-svstat /run/service/dashboard 2>/dev/null || echo "unknown")
    tg=$(python3 -c 'import json; d=json.load(open("'"$GW_STATE"'")); print(d.get("platforms",{}).get("octainfra:telegram",{}).get("state","wait"))' 2>/dev/null || echo "wait")
    if { [ "$code" = "200" ] || [ "$code" = "302" ]; } && [ "$tg" = "connected" ]; then
      case "$dash" in
        down*)
          ok=1
          log "HEALTHY after $((i*5))s: http=$code dash=[$dash] tg=$tg"
          break ;;
        *)
          log "waiting s6 dashboard down: http=$code dash=[$dash] tg=$tg" ;;
      esac
    else
      log "waiting ($((i*5))s): http=$code dash=[$dash] tg=$tg"
    fi
    sleep 5
  done

  if [ "$ok" -eq 1 ]; then
    pub=$(curl -ks -o /dev/null -w '%{http_code}' --max-time 8 https://hermes.octalectzz.my.id/api/health 2>/dev/null || echo "000")
    wstat=$(docker exec --user hermes hermes /opt/hermes/bin/hermes webapp --status 2>&1 | tail -5 | tr '\n' ' ')
    log "pub_health=$pub webapp_status=[$wstat]"
    notify_tg "SUCCESS" "http_9119=$code pub=$pub s6_dashboard=down tg=connected"
    log "END SUCCESS"
    exit 0
  fi

  log "FAIL health gate after 600s; rolling back to s6 dashboard"
  docker logs hermes --tail 50 >> "$LOG" 2>&1
  cp -a "$ROLLBACK_COMPOSE" "$COMPOSE"
  docker exec --user hermes hermes /opt/hermes/bin/hermes config set webapp.enabled false >> "$LOG" 2>&1 || true
  docker compose up -d --no-deps hermes >> "$LOG" 2>&1 || true
  for i in $(seq 1 60); do
    code=$(probe_http)
    if [ "$code" = "200" ] || [ "$code" = "302" ]; then log "rollback http=$code after $((i*5))s"; break; fi
    sleep 5
  done
  sleep 10
  notify_tg "ROLLED_BACK" "reverted to s6 dashboard on 9119"
  log "END ROLLED_BACK"
  exit 20
} 2>&1 | tee -a "$LOG"
