#!/usr/bin/env bash
# 9Router cutover runner 0.5.128 -> 0.5.131 — detached host-side, auto-rollback.
set -uo pipefail

STACK=/opt/octa/stacks/router
COMPOSE="$STACK/compose.yaml"
BACKUP="$STACK/compose.yaml.backup_0.5.128"
NEW=ghcr.io/decolua/9router:0.5.131
OLD=ghcr.io/decolua/9router:0.5.128
TS=$(TZ=Asia/Jakarta date +%Y%m%dT%H%M%S)
LOG=/opt/octa/logs/router-cutover-0.5.131-$TS.log
mkdir -p /opt/octa/logs

log() { printf '[%s] %s\n' "$(TZ=Asia/Jakarta date '+%F %T %Z')" "$*"; }

{
  log "START cutover 9router $OLD -> $NEW"

  cp -a "$COMPOSE" "$BACKUP" || { log "FAIL cannot write backup"; exit 11; }
  chmod 600 "$BACKUP"
  log "backup written: $BACKUP"

  docker image inspect "$NEW" >/dev/null 2>&1 || { log "FAIL target image missing: $NEW"; exit 12; }
  log "target digest: $(docker image inspect "$NEW" --format '{{index .RepoDigests 0}}')"
  log "old digest: $(docker image inspect "$OLD" --format '{{index .RepoDigests 0}}')"

  python3 - "$COMPOSE" "$NEW" <<'PY' || { log "FAIL patch"; exit 13; }
import re, sys, pathlib
p = pathlib.Path(sys.argv[1]); new = sys.argv[2]
s = p.read_text()
n = re.sub(r"(?m)^(\s*image:\s*)ghcr\.io/decolua/9router:[^\s#]+", r"\g<1>" + new, s)
if n == s:
    sys.exit("image line not found")
p.write_text(n)
print("patched ->", new)
PY

  cd "$STACK" || exit 14
  docker compose config -q || { log "FAIL compose invalid"; cp -a "$BACKUP" "$COMPOSE"; exit 15; }
  log "compose valid"

  log "recreating router"
  docker compose up -d --no-deps router || log "WARN compose up returned nonzero"

  ok=0
  for i in $(seq 1 40); do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 http://127.0.0.1:20128/api/health 2>/dev/null)
    if [ "$code" = "200" ]; then ok=1; log "health 200 after $((i*3))s"; break; fi
    sleep 3
  done

  if [ "$ok" -ne 1 ]; then
    log "FAIL health gate; rolling back to $OLD"
    cp -a "$BACKUP" "$COMPOSE"
    docker compose up -d --no-deps router
    for i in $(seq 1 20); do
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 http://127.0.0.1:20128/api/health 2>/dev/null)
      [ "$code" = "200" ] && { log "rollback healthy after $((i*3))s"; break; }
      sleep 3
    done
    log "END ROLLED_BACK"
    exit 20
  fi

  log "version endpoint: $(curl -s --max-time 6 http://127.0.0.1:20128/api/version)"
  log "runtime version: $(docker exec router node -p 'require("/app/package.json").version' 2>&1)"
  log "restartcount: $(docker inspect router --format '{{.RestartCount}}')"
  log "pub health: $(curl -ks -o /dev/null -w '%{http_code}' --max-time 8 https://router.octalectzz.my.id/api/health)"
  log "END SUCCESS"
} 2>&1 | tee -a "$LOG"
