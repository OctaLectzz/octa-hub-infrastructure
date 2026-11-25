#!/usr/bin/env bash
# Scoped stop: only the ERP server process (recorded PID, else verified single-candidate discovery).
set -uo pipefail
F=/run/erp-next-server/in-container.pid
kill_pid() { docker exec -u 0 code-server sh -c "kill -TERM $1 2>/dev/null || true; i=0; while [ \$i -lt 20 ]; do kill -0 $1 2>/dev/null || exit 0; sleep 0.5; i=\$((i+1)); done; kill -KILL $1 2>/dev/null || true"; }

pid=""
if [ -f "$F" ]; then pid=$(tr -d "[:space:]" < "$F"); fi
case "${pid:-}" in ''|*[!0-9]*) pid="";; esac

if [ -n "$pid" ]; then
  cmd=$(docker exec -u 0 code-server sh -c "tr \"\\0\" \" \" < /proc/$pid/cmdline 2>/dev/null")
  case "$cmd" in next-server*) echo "erp-next-stop: verified recorded pid=$pid"; kill_pid "$pid"; rm -f "$F"; exit 0;; esac
  echo "erp-next-stop: recorded pid=$pid no longer matches; falling back"
fi

cands=$(docker exec -u 0 code-server sh -c 'for p in $(pgrep -f next-server 2>/dev/null); do cmd=$(tr "\0" " " < /proc/$p/cmdline 2>/dev/null); case "$cmd" in next-server*) echo "$p";; esac; done')
count=$(printf '%s\n' "$cands" | grep -c '[0-9]')
if [ "$count" -eq 1 ]; then
  echo "erp-next-stop: single verified candidate pid=$cands"
  kill_pid "$cands"; rm -f "$F"; exit 0
fi
echo "erp-next-stop: refusing to kill ($count candidates)"; exit 0
