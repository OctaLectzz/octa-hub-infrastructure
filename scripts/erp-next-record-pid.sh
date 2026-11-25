#!/usr/bin/env bash
# Record the in-container ERP PID for scoped stop. Retries until the process exists.
set -uo pipefail
OUT=/run/erp-next-server/in-container.pid
for i in $(seq 1 12); do
  pid=$(docker exec -u 0 code-server sh -c 'for p in $(pgrep -f next-server 2>/dev/null); do cmd=$(tr "\0" " " < /proc/$p/cmdline 2>/dev/null); case "$cmd" in next-server*) echo "$p";; esac; done | tail -1')
  case "${pid:-}" in
    ''|*[!0-9]*) sleep 5;;
    *) printf '%s\n' "$pid" > "$OUT"; chmod 600 "$OUT"; echo "erp-next-record-pid: recorded pid=$pid (attempt $i)"; exit 0;;
  esac
done
echo "erp-next-record-pid: WARN no process found after retries; stop will use verified discovery"
exit 0
