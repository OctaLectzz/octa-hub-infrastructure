#!/usr/bin/env bash
# Detached host-side cutover runner for Hermes Agent.
# Target: nousresearch/hermes-agent:v1.0.0-desktop -> v1.0.1-desktop
# Sequence: wait idle -> stop container -> quiescent snapshot (pre-hermes-v1.0.1)
#           -> purge superseded pre-hermes-v1.0.0 -> patch compose -> recreate ->
#           health gate (720s watchdog) -> git commit+push -> Telegram report | auto-rollback.
set -uo pipefail

STACK=/opt/octa/stacks/hermes
COMPOSE="$STACK/compose.yaml"
NEW=nousresearch/hermes-agent:v1.0.1-desktop
OLD=nousresearch/hermes-agent:v1.0.0-desktop
GW_STATE=/opt/octa/data/hermes/gateway_state.json
BACKUP_DIR=/opt/octa/backups/pre-hermes-v1.0.1
OLD_SNAP_DIR=/opt/octa/backups/pre-hermes-v1.0.0
SNAP_SCRIPT=/opt/octa/scripts/hermes-refresh-snapshot.py
ROLLBACK_COMPOSE="$STACK/compose.yaml.backup_v1.0.0-desktop_v1cutover"
TS=$(TZ=Asia/Jakarta date +%Y%m%dT%H%M%S)
LOG=/opt/octa/logs/hermes-cutover-v1.0.1-$TS.log
mkdir -p /opt/octa/logs

log() { printf '[%s] %s\n' "$(TZ=Asia/Jakarta date '+%F %T %Z')" "$*"; }
probe_http() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:9119/ 2>/dev/null || echo "000"; }

wait_turn_idle() {
  log "Waiting for calling agent turn to finish cleanly (active_agents==0, max 120s)..."
  local deadline=$(( $(date +%s) + 120 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    local active
    active=$(python3 -c 'import json; d=json.load(open("'"$GW_STATE"'")); print(d.get("active_agents", 0))' 2>/dev/null || echo "0")
    if [ "$active" = "0" ]; then
      log "active_agents=0; sleeping 15s for Telegram delivery, DB commit and bubble cleanup grace"
      sleep 15
      return 0
    fi
    sleep 3
  done
  log "Grace cap (120s) reached; sleeping 10s and proceeding"
  sleep 10
}

wait_healthy() {
  local deadline=$(( $(date +%s) + $1 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    local code ver gw_up tg_ok
    code=$(probe_http)
    if [ "$code" = "200" ] || [ "$code" = "302" ]; then
      ver=$(docker exec --user hermes hermes /opt/hermes/bin/hermes --version 2>/dev/null | head -1 || true)
      gw_up=$(docker exec hermes sh -c '
        found=0
        for d in /run/hermes-service/gateway-* /run/service/gateway-*; do
          if [ -e "$d" ]; then found=1; /command/s6-svstat "$d" 2>/dev/null; break; fi
        done
        [ "$found" = "0" ] && echo "missing-scandir"' 2>/dev/null || true)
      tg_ok=$(python3 -c 'import json; d=json.load(open("'"$GW_STATE"'")); p=d.get("platforms",{}); print("ok" if str(d.get("code_version","")).startswith("1.0.1") and p.get("octainfra:telegram",{}).get("state")=="connected" else "wait")' 2>/dev/null || echo "wait")
      case "$ver" in
        *v1.0.1*)
          case "$gw_up" in
            up*)
              if [ "$tg_ok" = "ok" ]; then
                log "HEALTHY: http=$code ver=[$ver] gw=[$gw_up] tg=connected"
                return 0
              fi
              log "waiting tg connected: http=$code ver=[$ver] gw_up=yes tg=$tg_ok" ;;
            *) log "waiting gateway service up: http=$code gw=[$gw_up]" ;;
          esac ;;
        *) log "http=$code waiting v1.0.1 ver=[$ver]" ;;
      esac
    fi
    sleep 5
  done
  return 1
}

report() {
  local status="$1" downtime="$2" note="$3"
  python3 - "$status" "$downtime" "$note" "$LOG" <<'PY' 2>&1 | tee -a "$LOG"
import json, subprocess, sys, time, urllib.request
from pathlib import Path

status, downtime, note, logf = sys.argv[1:5]
token = None
for line in Path("/opt/octa/data/hermes/profiles/octainfra/.env").read_text(encoding="utf-8").splitlines():
    if line.strip().startswith("TELEGRAM_BOT_TOKEN="):
        token = line.split("=", 1)[1].strip().strip("'\""); break

def run(cmd, t=40):
    try:
        return (subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=t).stdout or "").strip()
    except Exception:
        return ""

ver = run("docker exec --user hermes hermes /opt/hermes/bin/hermes --version 2>/dev/null | head -1")
img = run("docker inspect hermes --format '{{.Config.Image}}|{{.State.Status}}|restarts={{.RestartCount}}|oom={{.State.OOMKilled}}'")
df  = run("df -h / | tail -1")
free = run("free -h | awk 'NR==2{print $2\" total / \"$7\" avail\"}'")
svstat = run("docker exec hermes sh -c 'for d in /run/hermes-service/gateway-* /run/service/gateway-*; do [ -e \"$d\" ] && /command/s6-svstat \"$d\"; done' 2>/dev/null | head -3")
boot = run("docker exec hermes tail -n 12 /opt/data/logs/container-boot.log 2>/dev/null")
gw = {}
try:
    gw = json.loads(Path("/opt/octa/data/hermes/gateway_state.json").read_text())
except Exception:
    pass
plats = gw.get("platforms", {})
conn = sum(1 for v in plats.values() if isinstance(v, dict) and v.get("state") == "connected")
probes = {"hermes_9119": run("curl -s -o /dev/null -w '%{http_code}' --max-time 6 http://127.0.0.1:9119/"),
          "api_8642": run("curl -s -o /dev/null -w '%{http_code}' --max-time 6 http://127.0.0.1:8642/v1/models"),
          "router": run("curl -s -o /dev/null -w '%{http_code}' --max-time 6 http://127.0.0.1:20128/api/health"),
          "n8n": run("curl -s -o /dev/null -w '%{http_code}' --max-time 6 http://127.0.0.1:5678/healthz/readiness"),
          "waha": run("curl -s -o /dev/null -w '%{http_code}' --max-time 6 http://127.0.0.1:3001/ping"),
          "public_hermes": run("curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://hermes.octalectzz.my.id/")}
ctrs = run("docker ps --format '{{.Names}}={{.Status}}' | sort")
now = time.strftime("%d %b %Y, %H:%M WIB", time.localtime(time.time() + 7*3600))
ok = status == "SUCCESS"
badge = "==SELESAI & VERIFIED==" if ok else ("==ROLLED BACK==" if status == "ROLLED_BACK" else "==GAGAL SEBELUM CUTOVER==")
title = ("# 🛡️ Cutover Hermes `v1.0.0-desktop → v1.0.1-desktop`" if ok
         else "# 🚨 Alert Cutover Hermes — Tidak Selesai")
md = f"""{title}
*Verifikasi Pasca-Cutover Detached Runner + Watchdog 720 s & Auto-Rollback | {now}*

- Host: `octa-host (VM 238, Ubuntu 24.04.5)`  
- Waktu: <tg-time unix="{int(time.time())}" format="wDT">{now}</tg-time>  
- Status: {badge}  
- Downtime Terukur: `{downtime} detik`  

---

## Hasil Verifikasi

| Item | Nilai Terukur |
| :--- | :--- |
| Image / Status | `{img}` |
| Versi Runtime | `{ver}` |
| Platform Connected | `{conn}/{len(plats)}` |
| Probe `hermes:9119` | `{probes['hermes_9119']}` |
| Probe API `8642` | `{probes['api_8642']}` |
| Probe publik Hermes | `{probes['public_hermes']}` |
| 9Router / n8n / WAHA | `{probes['router']}` / `{probes['n8n']}` / `{probes['waha']}` |
| Disk `/` | `{df.split()[3] if df else '?'} free` |
| RAM | `{free}` |

<details><summary>▶️ Bukti Runtime: s6, container-boot.log, 7 Container & Snapshot (Tap untuk Buka/Tutup)</summary>

```text
--- s6 gateway svstat ---
{svstat}

--- container-boot.log (tail) ---
{boot}

--- 7 containers ---
{ctrs}
```

- Snapshot pra-cutover: `{note}`

</details>

---

> 💡 **Kesimpulan**:
> {"Cutover berhasil. Hermes v1.0.1-desktop aktif dengan seluruh platform tersambung; snapshot rollback tersimpan lokal." if ok else "Health gate tidak terpenuhi. Status akhir wajib diverifikasi manual dari log; jangan klaim sukses tanpa bukti probe."}
"""
if token:
    for kind, payload in (("rich", {"chat_id": 1631717152, "rich_message": {"markdown": md}}),
                          ("plain", {"chat_id": 1631717152, "text": md[:3800]})):
        try:
            req = urllib.request.Request(
                f"https://api.telegram.org/bot{token}/{'sendRichMessage' if kind=='rich' else 'sendMessage'}",
                data=json.dumps(payload).encode(), headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=25) as r:
                res = json.loads(r.read().decode())
                print(f"notify_{kind}_ok={res.get('ok')} msg_id={res.get('result',{}).get('message_id')}")
                break
        except Exception as e:
            print(f"notify_{kind}_failed {str(e)[:140]}")
else:
    print("no_token_found")
PY
}

{
  log "START hermes cutover $OLD -> $NEW"

  wait_turn_idle

  cur=$(docker inspect hermes --format '{{.Config.Image}}' 2>/dev/null || echo missing)
  [ "$cur" = "$OLD" ] || { log "FAIL unexpected running image: $cur"; exit 10; }
  docker image inspect "$NEW" >/dev/null 2>&1 || { log "FAIL target image missing: $NEW"; exit 12; }
  docker image inspect "$OLD" >/dev/null 2>&1 || { log "FAIL rollback image missing: $OLD"; exit 13; }
  free_b=$(df -B1 / | awk 'NR==2{print $4}')
  [ "$free_b" -ge 6000000000 ] || { log "FAIL disk headroom ${free_b}B < 6GB"; exit 17; }
  log "preflight ok: image=$cur free=${free_b}B"
  df -B1 / | tail -1 | tee -a "$LOG"

  # Preserve a byte-exact compose for rollback before any edit.
  cp -a "$COMPOSE" "$ROLLBACK_COMPOSE"; chmod 600 "$ROLLBACK_COMPOSE"

  T_START=$(date +%s)

  # 1. Quiesce the old writer so the snapshot is a true restore point.
  log "Stopping hermes container for quiescent snapshot"
  docker stop --time 30 hermes >> "$LOG" 2>&1
  sleep 2
  STATE=$(docker inspect hermes --format '{{.State.Status}}' 2>/dev/null || echo unknown)
  log "hermes state after stop: $STATE"

  # 2. Refresh the snapshot (parameterized DEST) with no writer active; fail closed.
  if python3 "$SNAP_SCRIPT" "$BACKUP_DIR" >> "$LOG" 2>&1; then
    log "Snapshot refresh PASSED: $BACKUP_DIR"
  else
    log "FAIL snapshot refresh; restoring old image and aborting cutover"
    docker compose -f "$COMPOSE" up -d --no-deps hermes >> "$LOG" 2>&1
    T_END=$(date +%s); DOWNTIME=$((T_END - T_START))
    report "ABORTED" "$DOWNTIME" "snapshot_refresh_failed; image unchanged ($OLD)" | tee -a "$LOG"
    exit 30
  fi

  # 3. Owner-authorized: purge superseded pre-hermes-v1.0.0 snapshot.
  if [ -d "$OLD_SNAP_DIR" ]; then rm -rf "$OLD_SNAP_DIR" && log "removed old snapshot $OLD_SNAP_DIR"; fi
  df -B1 / | tail -1 | tee -a "$LOG"

  # 4. Patch image tag and verify compose before recreate.
  python3 - "$COMPOSE" "$NEW" <<'PY' >> "$LOG" 2>&1 || { log "FAIL patch"; docker compose -f "$COMPOSE" up -d --no-deps hermes >> "$LOG" 2>&1; exit 14; }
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
  if ! docker compose config -q >> "$LOG" 2>&1; then
    log "FAIL compose invalid; restoring old compose and image"
    cp -a "$ROLLBACK_COMPOSE" "$COMPOSE"
    docker compose up -d --no-deps hermes >> "$LOG" 2>&1
    exit 16
  fi
  log "compose validated OK"

  log "Executing docker compose up -d --no-deps hermes"
  docker compose up -d --no-deps hermes >> "$LOG" 2>&1 || log "WARN compose up returned nonzero"

  if wait_healthy 720; then
    T_END=$(date +%s); DOWNTIME=$((T_END - T_START))
    log "Cutover healthy in ${DOWNTIME}s; stabilizing 15s"
    sleep 15
    log "container-boot.log tail:"; docker exec hermes tail -n 15 /opt/data/logs/container-boot.log 2>&1 | tee -a "$LOG"
    python3 -c 'import json;d=json.load(open("/opt/octa/data/hermes/gateway_state.json"));print("post_code_version=",d.get("code_version"),"profiles=",len(d.get("served_profiles",[])),"platforms_connected=",sum(1 for v in d.get("platforms",{}).values() if isinstance(v,dict) and v.get("state")=="connected"))' 2>&1 | tee -a "$LOG"

    # 5. Owner-instructed: commit and push all approved infra changes.
    cd /opt/octa || exit 30
    git add stacks/hermes/compose.yaml stacks/code-server/compose.yaml stacks/router/compose.yaml stacks/n8n/.env.example scripts/hermes-refresh-snapshot.py scripts/router-cutover-0.6.1.sh scripts/hermes-cutover-v1.0.1.sh >> "$LOG" 2>&1
    if git diff --cached --quiet; then
      GITRES="nothing-to-commit"; log "git: nothing staged"
    else
      if git commit -m "ops(upgrade): n8n 3.5.6, 9router 0.6.1, code-server 4.150.0, hermes v1.0.1-desktop, docker-ce 29.10.2" >> "$LOG" 2>&1; then
        GITRES="committed"
      else
        GITRES="commit-failed"
      fi
    fi
    if [ "$GITRES" = "committed" ]; then
      if git push origin main >> "$LOG" 2>&1; then GITPUSH="pushed-to-origin/main"; else GITPUSH="push-failed"; fi
    else
      GITPUSH="skipped"
    fi
    log "git: $GITRES / $GITPUSH"

    report "SUCCESS" "$DOWNTIME" "snapshot=$BACKUP_DIR; git=$GITRES/$GITPUSH" | tee -a "$LOG"
    log "END SUCCESS (downtime=${DOWNTIME}s)"
    exit 0
  fi

  log "FAIL health gate after 720s; auto-rollback to $OLD"
  docker logs hermes --tail 60 >> "$LOG" 2>&1
  cp -a "$ROLLBACK_COMPOSE" "$COMPOSE"
  cd "$STACK" && docker compose up -d --no-deps hermes >> "$LOG" 2>&1 || log "WARN rollback up nonzero"
  for i in $(seq 1 90); do
    code=$(probe_http)
    if [ "$code" = "200" ] || [ "$code" = "302" ]; then log "rollback http=$code after $((i*5))s"; break; fi
    sleep 5
  done
  T_END=$(date +%s); DOWNTIME=$((T_END - T_START))
  sleep 15
  report "ROLLED_BACK" "$DOWNTIME" "rollback_to=$OLD; restore_schema_from=$ROLLBACK_COMPOSE" | tee -a "$LOG"
  log "END ROLLED_BACK"
  exit 20
} 2>&1 | tee -a "$LOG"
