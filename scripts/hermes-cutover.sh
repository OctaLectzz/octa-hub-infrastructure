#!/usr/bin/env bash
# Phase 2B detached host-side cutover runner for Hermes Agent.
# Target: nousresearch/hermes-agent:v0.22.5 -> v0.23.3-desktop
# Fixed for v0.23.3 S6_DYNAMIC_SCANDIR (/run/hermes-service/gateway-*).
set -uo pipefail

STACK=/opt/octa/stacks/hermes
COMPOSE="$STACK/compose.yaml"
BACKUP="$STACK/compose.yaml.backup_v0.22.5_20261125"
NEW=nousresearch/hermes-agent:v0.23.3-desktop
OLD=nousresearch/hermes-agent:v0.22.5
GW_STATE=/opt/octa/data/hermes/gateway_state.json
TS=$(TZ=Asia/Jakarta date +%Y%m%dT%H%M%S)
LOG=/opt/octa/logs/hermes-cutover-$TS.log
mkdir -p /opt/octa/logs

log() { printf '[%s] %s\n' "$(TZ=Asia/Jakarta date '+%F %T %Z')" "$*"; }

probe_http() {
  curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:9119/ 2>/dev/null || echo "000"
}

wait_turn_idle() {
  log "Waiting for calling agent turn to finish cleanly (active_agents==0, max 45s)..."
  local deadline=$(( $(date +%s) + 45 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    local active
    active=$(python3 -c 'import json; d=json.load(open("'"$GW_STATE"'")); print(d.get("active_agents", 0))' 2>/dev/null || echo "0")
    if [ "$active" = "0" ]; then
      log "active_agents=0 detected; sleeping 8s for Telegram delivery & bubble cleanup grace"
      sleep 8
      return 0
    fi
    sleep 2
  done
  log "Grace cap (45s) reached; sleeping 5s and proceeding"
  sleep 5
}

wait_healthy() {
  local deadline=$(( $(date +%s) + $1 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    local code ver gw_up tg_ok
    code=$(probe_http)
    if [ "$code" = "200" ] || [ "$code" = "302" ]; then
      ver=$(docker exec --user hermes hermes /opt/hermes/bin/hermes --version 2>/dev/null | head -1 || true)
      gw_up=$(docker exec hermes sh -c '
        if [ -d /run/hermes-service/gateway-default ]; then /command/s6-svstat /run/hermes-service/gateway-default
        elif [ -d /run/service/gateway-default ]; then /command/s6-svstat /run/service/gateway-default
        else echo "missing-scandir"
        fi' 2>/dev/null || true)
      tg_ok=$(python3 -c 'import json; d=json.load(open("'"$GW_STATE"'")); p=d.get("platforms",{}); print("ok" if d.get("code_version")=="0.23.3" and p.get("octainfra:telegram",{}).get("state")=="connected" else "wait")' 2>/dev/null || echo "wait")
      case "$ver" in
        *v0.23.3*)
          case "$gw_up" in
            up*)
              if [ "$tg_ok" = "ok" ]; then
                log "HEALTHY: http=$code ver=[$ver] gw=[$gw_up] tg=connected"
                return 0
              fi
              log "waiting tg connected: http=$code ver=v0.23.3 gw_up=yes tg=$tg_ok"
              ;;
            *) log "waiting gateway-default up: http=$code gw=[$gw_up]" ;;
          esac
          ;;
        *) log "http=$code waiting v0.23.3 ver=[$ver]" ;;
      esac
    fi
    sleep 5
  done
  return 1
}

{
  log "START hermes cutover $OLD -> $NEW"

  wait_turn_idle

  [ -f "$BACKUP" ] || { cp -a "$COMPOSE" "$BACKUP" && chmod 600 "$BACKUP"; }
  [ -f /opt/octa/backups/phase2b-hermes-pre-v0.23.3/SHA256SUMS ] || { log "FAIL Gate B1 backup missing"; exit 11; }
  docker image inspect "$NEW" >/dev/null 2>&1 || { log "FAIL target image missing: $NEW"; exit 12; }
  docker image inspect "$OLD" >/dev/null 2>&1 || { log "FAIL rollback image missing: $OLD"; exit 13; }

  python3 - "$COMPOSE" "$NEW" <<'PY' || { log "FAIL patch"; exit 14; }
import re, sys, pathlib
p = pathlib.Path(sys.argv[1]); new = sys.argv[2]
s = p.read_text()
n = re.sub(r"(?m)^(\s*image:\s*)nousresearch/hermes-agent:[^\s#]+", r"\g<1>" + new, s)
if n == s:
    sys.exit("image line not found or already patched")
p.write_text(n)
print("patched ->", new)
PY
  cd "$STACK" || exit 15
  docker compose config -q || { log "FAIL compose invalid; restoring backup"; cp -a "$BACKUP" "$COMPOSE"; exit 16; }
  log "compose validated OK"

  T_START=$(date +%s)
  log "Executing docker compose up -d --no-deps hermes"
  docker compose up -d --no-deps hermes || log "WARN compose up returned nonzero"

  if wait_healthy 420; then
    T_END=$(date +%s)
    DOWNTIME=$((T_END - T_START))
    log "Cutover healthy in ${DOWNTIME}s; stabilizing 10s before verification"
    sleep 10
    python3 /opt/octa/scripts/hermes-post-report.py "SUCCESS" "$DOWNTIME" "$LOG" || log "WARN post-report exited nonzero"
    log "END SUCCESS (downtime=${DOWNTIME}s)"
    exit 0
  fi

  log "FAIL health gate after 420s; initiating auto-rollback to $OLD"
  cp -a "$BACKUP" "$COMPOSE"
  docker compose up -d --no-deps hermes || log "WARN rollback compose up nonzero"
  for i in $(seq 1 60); do
    code=$(probe_http)
    if [ "$code" = "200" ] || [ "$code" = "302" ]; then
      log "rollback http=$code after $((i*5))s"
      break
    fi
    sleep 5
  done
  T_END=$(date +%s)
  DOWNTIME=$((T_END - T_START))
  sleep 10
  python3 /opt/octa/scripts/hermes-post-report.py "ROLLED_BACK" "$DOWNTIME" "$LOG" || log "WARN rollback-report exited nonzero"
  log "END ROLLED_BACK"
  exit 20
} 2>&1 | tee -a "$LOG"
