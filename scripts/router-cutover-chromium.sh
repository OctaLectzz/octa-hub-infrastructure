#!/usr/bin/env bash
# 9Router chromium overlay cutover — detached host-side, survives agent turn loss.
# Usage: router-cutover-chromium.sh [version] (default: 0.6.3)
set -uo pipefail

VER="${1:-0.6.3}"
STACK=/opt/octa/stacks/router
COMPOSE="$STACK/compose.yaml"
DOCKERFILE="$STACK/Dockerfile"
NEW_IMG="octa-local/9router-chromium:${VER}"
TS=$(TZ=Asia/Jakarta date +%Y%m%dT%H%M%S)
BACKUP="$STACK/compose.yaml.backup-pre-${VER}-$TS"
LOG=/opt/octa/logs/router-cutover-chromium-$TS.log
mkdir -p /opt/octa/logs

log() { printf "[%s] %s\n" "$(TZ=Asia/Jakarta date "+%F %T %Z")" "$*"; }

{
  OLD_IMG=$(awk "/image:/{print \$2; exit}" "$COMPOSE" 2>/dev/null || echo "unknown")
  log "START cutover 9router $OLD_IMG -> $NEW_IMG"

  if ! docker image inspect "$NEW_IMG" >/dev/null 2>&1; then
    log "FAIL target image missing: $NEW_IMG"; exit 12
  fi
  if [ ! -f "$DOCKERFILE" ]; then
    log "FAIL missing $DOCKERFILE"; exit 12
  fi

  cp -a "$COMPOSE" "$BACKUP" || { log "FAIL cannot write backup"; exit 11; }
  chmod 600 "$BACKUP"
  log "backup written: $BACKUP"

  cat <<YAML > "$COMPOSE"
services:
  router:
    image: ${NEW_IMG}
    build:
      context: .
      dockerfile: Dockerfile
      args:
        BASE_IMAGE: ghcr.io/decolua/9router:${VER}
    container_name: router
    restart: unless-stopped
    shm_size: "1gb"
    env_file:
      - .env
    environment:
      DATA_DIR: /app/data
      PORT: "20128"
      HOSTNAME: "0.0.0.0"
      NODE_ENV: production
      CHROME_PATH: /usr/local/bin/router-chrome
      NINEROUTER_BROWSER_BIN: /usr/local/bin/router-chrome
    ports:
      - "20128:20128"
    volumes:
      - /opt/octa/data/router:/app/data
    networks:
      - octa-hub
      - default
    security_opt:
      - no-new-privileges:true
    init: true
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"

networks:
  octa-hub:
    external: true
    name: octa-hub
YAML
  chmod 600 "$COMPOSE"

  cd "$STACK" || exit 14
  docker compose config -q || { log "FAIL compose invalid"; cp -a "$BACKUP" "$COMPOSE"; exit 15; }
  log "compose valid"

  log "recreating router"
  docker compose up -d --no-deps --no-build router || log "WARN compose up returned nonzero"

  ok=0
  for i in $(seq 1 40); do
    code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 4 http://127.0.0.1:20128/api/health 2>/dev/null)
    if [ "$code" = "200" ]; then ok=1; log "health 200 after $((i*3))s"; break; fi
    sleep 3
  done

  if [ "$ok" -ne 1 ]; then
    log "FAIL health gate; rolling back to $OLD_IMG"
    cp -a "$BACKUP" "$COMPOSE"
    docker compose up -d --no-deps --no-build router
    for i in $(seq 1 20); do
      code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 4 http://127.0.0.1:20128/api/health 2>/dev/null)
      [ "$code" = "200" ] && { log "rollback healthy after $((i*3))s"; break; }
      sleep 3
    done
    log "END ROLLED_BACK"
    exit 20
  fi

  log "version endpoint: $(curl -s --max-time 6 http://127.0.0.1:20128/api/version)"
  log "runtime image: $(docker inspect router --format "{{.Config.Image}}")"
  log "runtime pkg version: $(docker exec router node -p 'require("/app/package.json").version' 2>&1)"
  log "chrome version: $(docker exec -u node router /usr/local/bin/router-chrome --headless --version 2>&1)"
  log "xvfb path: $(docker exec -u node router which Xvfb 2>&1)"
  log "shm: $(docker exec router df -h /dev/shm | tail -n 1)"
  log "restartcount: $(docker inspect router --format "{{.RestartCount}}")"
  log "END SUCCESS"
} 2>&1 | tee -a "$LOG"
