#!/usr/bin/env bash
# Detached runner for router logging recreation.
set -uo pipefail
STACK=/opt/octa/stacks/router
TS=$(TZ=Asia/Jakarta date +%Y%m%dT%H%M%S)
LOG=/opt/octa/logs/router-recreate-logging-$TS.log
mkdir -p /opt/octa/logs
log() { printf "[%s] %s\n" "$(TZ=Asia/Jakarta date "+%F %T %Z")" "$*"; }

{
  log "START router recreate logging"
  cd "$STACK"
  docker compose config -q || { log "FAIL compose config invalid"; exit 1; }
  docker compose up -d --no-deps router || log "WARN compose up exited nonzero"
  for i in $(seq 1 40); do
    code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 4 http://127.0.0.1:20128/api/health 2>/dev/null || true)
    if [ "$code" = "200" ]; then log "health 200 after $((i*3))s"; exit 0; fi
    sleep 3
  done
  log "FAIL health gate did not return 200"
  exit 2
} 2>&1 | tee -a "$LOG"
