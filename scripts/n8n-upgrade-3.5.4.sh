#!/usr/bin/env bash
# Controlled upgrade: n8n + n8n-runner 2.50.8 -> 3.5.4 (lockstep, one-way major).
# Keeps n8n-postgres untouched (--no-deps). Strict pre-checks & fresh backup.
set -euo pipefail

TARGET="3.5.4"
OLD="2.50.8"
STACK_DIR="/opt/octa/stacks/n8n"
BK_DIR="/opt/octa/backups/upgrade-20261209/n8n-pre-3.5.4"
LOG="/opt/octa/logs/n8n-upgrade-3.5.4-$(TZ=Asia/Jakarta date +%Y%m%dT%H%M%S).log"

mkdir -p "$BK_DIR" "$(dirname "$LOG")"
chmod 700 "$BK_DIR"
log() { printf '[%s] %s\n' "$(TZ=Asia/Jakarta date '+%F %T %Z')" "$*" | tee -a "$LOG"; }

log "START n8n + n8n-runner upgrade $OLD -> $TARGET"
df -B1 / | tail -1 | tee -a "$LOG"

# 1. Verify current version and quiet window (0 running executions)
CUR_VER=$(docker exec n8n n8n --version 2>/dev/null | tr -d '\r')
log "Current n8n version: $CUR_VER"
if [ "$CUR_VER" != "$OLD" ]; then
  log "ABORT expected $OLD, found $CUR_VER"; exit 11
fi

RUNNING=$(docker exec n8n-postgres psql -U n8n_admin -d n8n -tAc "SELECT count(*) FROM execution_entity WHERE status='running';")
log "Currently running executions: $RUNNING"
if [ "$RUNNING" != "0" ]; then
  log "ABORT non-zero running executions ($RUNNING); wait for quiet window"; exit 12
fi

LAST_MIG=$(docker exec n8n-postgres psql -U n8n_admin -d n8n -tAc "SELECT id||'|'||name FROM migrations ORDER BY id DESC LIMIT 1;")
log "Pre-upgrade newest migration: $LAST_MIG"
echo "$LAST_MIG" > "$BK_DIR/last_migration_pre.txt"

# 2. Fresh pre-3.5.4 Postgres dump + home tar + .env/compose backup
docker exec n8n-postgres pg_dump -U n8n_admin -d n8n -Fc > "$BK_DIR/n8n_pre_3.5.4.dump"
chmod 600 "$BK_DIR/n8n_pre_3.5.4.dump"
HEAD5=$(head -c 5 "$BK_DIR/n8n_pre_3.5.4.dump")
test "$HEAD5" = "PGDMP" || { log "ABORT invalid dump header: $HEAD5"; exit 13; }
TOC_TABLES=$(docker exec -i n8n-postgres pg_restore --list < "$BK_DIR/n8n_pre_3.5.4.dump" | grep -c "TABLE DATA")
DUMP_SZ=$(stat -c %s "$BK_DIR/n8n_pre_3.5.4.dump")
DUMP_SHA=$(sha256sum "$BK_DIR/n8n_pre_3.5.4.dump" | awk '{print $1}')
log "Fresh Postgres dump OK: bytes=$DUMP_SZ table_data=$TOC_TABLES sha256=$DUMP_SHA"

tar -czf "$BK_DIR/n8n_home_pre_3.5.4.tar.gz" -C /opt/octa/data n8n
chmod 600 "$BK_DIR/n8n_home_pre_3.5.4.tar.gz"
cp -a "$STACK_DIR/.env" "$BK_DIR/.env.bak"
cp -a "$STACK_DIR/compose.yaml" "$BK_DIR/compose.yaml.bak"
chmod 600 "$BK_DIR/.env.bak" "$BK_DIR/compose.yaml.bak"
log "Backed up n8n home, .env, and compose.yaml to $BK_DIR (mode 600)"

# 3. Create rollback tags for 2.50.8
docker tag "docker.n8n.io/n8nio/n8n:$OLD" "docker.n8n.io/n8nio/n8n:rollback-$OLD"
docker tag "n8nio/runners:$OLD" "n8nio/runners:rollback-$OLD"
log "Tagged rollback-$OLD for n8n and runners"

# 4. Pre-pull 3.5.4 images
log "Pulling docker.n8n.io/n8nio/n8n:$TARGET and n8nio/runners:$TARGET ..."
docker pull "docker.n8n.io/n8nio/n8n:$TARGET" >> "$LOG" 2>&1
docker pull "n8nio/runners:$TARGET" >> "$LOG" 2>&1
log "Pre-pull complete"

# 5. Patch N8N_VERSION in .env
python3 - "$STACK_DIR/.env" "$OLD" "$TARGET" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
old, new = sys.argv[2], sys.argv[3]
lines = p.read_text(encoding="utf-8").splitlines(keepends=True)
changed = 0
out = []
for ln in lines:
    if ln.strip() == f"N8N_VERSION={old}":
        out.append(f"N8N_VERSION={new}\n")
        changed += 1
    else:
        out.append(ln)
assert changed == 1, f"expected 1 N8N_VERSION={old} line, got {changed}"
tmp = p.with_suffix(".env.tmp")
tmp.write_text("".join(out), encoding="utf-8")
tmp.chmod(0o600)
tmp.replace(p)
print("patched_env_ok=1")
PY
chmod 600 "$STACK_DIR/.env"

(cd "$STACK_DIR" && docker compose config -q)
log "docker compose config -q PASS"

# 6. Recreate ONLY n8n and n8n-runner
log "Recreating n8n and n8n-runner (--no-deps) ..."
(cd "$STACK_DIR" && docker compose up -d --no-deps n8n n8n-runner) >> "$LOG" 2>&1

# 7. Wait for readiness gate (max 150s for major migrations)
READY=0
for i in $(seq 1 50); do
  c1=$(curl -fsS -o /dev/null -w "%{http_code}" --max-time 5 http://127.0.0.1:5678/healthz 2>/dev/null || echo 000)
  c2=$(curl -fsS -o /dev/null -w "%{http_code}" --max-time 5 http://127.0.0.1:5678/healthz/readiness 2>/dev/null || echo 000)
  if [ "$c1" = "200" ] && [ "$c2" = "200" ]; then
    READY=1
    log "Readiness PASS at attempt $i (healthz=$c1 readiness=$c2)"
    break
  fi
  sleep 3
done
if [ "$READY" != "1" ]; then
  log "FAIL n8n did not become ready within 150s"
  docker logs n8n --tail 50 >> "$LOG" 2>&1
  exit 20
fi

sleep 6
NEW_VER=$(docker exec n8n n8n --version 2>/dev/null | tr -d '\r')
POST_MIG=$(docker exec n8n-postgres psql -U n8n_admin -d n8n -tAc "SELECT id||'|'||name FROM migrations ORDER BY id DESC LIMIT 1;")
POST_WF=$(docker exec n8n-postgres psql -U n8n_admin -d n8n -tAc "SELECT count(*)||' total / '||count(*) filter (where active)||' active' FROM workflow_entity;")
POST_EXEC=$(docker exec n8n-postgres psql -U n8n_admin -d n8n -tAc "SELECT status||'='||count(*) FROM execution_entity GROUP BY status ORDER BY status;" | tr '\n' ' ')
RUNNERS=$(docker logs n8n --since 3m 2>&1 | grep "Registered runner" || true)

log "Post version: $NEW_VER"
log "Post newest migration: $POST_MIG"
log "Post workflows: $POST_WF"
log "Post executions: $POST_EXEC"
log "Registered runners: $RUNNERS"

docker inspect n8n n8n-runner n8n-postgres --format '{{.Name}} image={{.Config.Image}} status={{.State.Status}} restarts={{.RestartCount}}' | tee -a "$LOG"
df -B1 / | tail -1 | tee -a "$LOG"
log "DONE n8n upgrade to $TARGET"
