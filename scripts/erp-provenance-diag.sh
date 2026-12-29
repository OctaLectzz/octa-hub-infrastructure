#!/usr/bin/env bash
# ERP artifact provenance diagnostic — READ-ONLY.
# Explains why /opt/octa/scripts/erp-build-guard.sh refuses to start the ERP.
# Never writes to the repo, never mints markers, never starts/stops services.
set -uo pipefail

CTR=code-server
REPO=/home/coder/syailendra-group/projects/syailendra-erp
AUTH=/etc/erp-build-allow-dirty

say() { printf '%s\n' "$*"; }

say "== ERP provenance diagnostic $(TZ=Asia/Jakarta date '+%F %T %Z') =="
say "unit_state=$(systemctl is-active erp-next-server 2>&1) enabled=$(systemctl is-enabled erp-next-server 2>&1)"

raw=$(docker exec -u 1000 "$CTR" bash -lc '
  set -uo pipefail
  cd '"$REPO"' || exit 90
  head=$(git rev-parse HEAD 2>/dev/null)
  head_ts=$(git log -1 --format=%ct HEAD 2>/dev/null)
  build_id=$(cat .next/BUILD_ID 2>/dev/null)
  build_ts=$(stat -c %Y .next/BUILD_ID 2>/dev/null)
  commit_marker=$(cat .next/BUILD_COMMIT 2>/dev/null)
  input_marker=$(cat .next/BUILD_INPUT_SHA256 2>/dev/null)
  dirty=$(git status --porcelain 2>/dev/null | wc -l | tr -d " ")
  owner=$(stat -c "%u:%g" .next 2>/dev/null)
  printf "head=%s\nhead_ts=%s\nbuild_id=%s\nbuild_ts=%s\ncommit_marker=%s\ninput_marker=%s\ndirty=%s\nnext_owner=%s\n" \
    "${head:-}" "${head_ts:-}" "${build_id:-}" "${build_ts:-}" "${commit_marker:-}" "${input_marker:-}" "${dirty:-}" "${owner:-}"
' 2>&1)

say "$raw"
eval "$(printf '%s\n' "$raw" | grep -E '^(head|head_ts|build_id|build_ts|commit_marker|input_marker|dirty|next_owner)=')"

rc=0
check() { # label condition detail
  if [ "$2" = "1" ]; then say "PASS  $1  ($3)"; else say "FAIL  $1  ($3)"; rc=1; fi
}

[ -n "${build_id:-}" ] && check "BUILD_ID present" 1 "$build_id" || check "BUILD_ID present" 0 "missing .next/BUILD_ID"
[ -n "${commit_marker:-}" ] && check "BUILD_COMMIT present" 1 "$commit_marker" || check "BUILD_COMMIT present" 0 "missing .next/BUILD_COMMIT"
[ -n "${input_marker:-}" ] && check "BUILD_INPUT_SHA256 present" 1 "${input_marker:0:16}…" || check "BUILD_INPUT_SHA256 present" 0 "missing .next/BUILD_INPUT_SHA256"

if [ -n "${build_ts:-}" ] && [ -n "${head_ts:-}" ]; then
  if [ "$build_ts" -ge "$head_ts" ]; then
    check "artifact not older than HEAD" 1 "build_ts=$build_ts head_ts=$head_ts"
  else
    age=$(( head_ts - build_ts ))
    check "artifact not older than HEAD" 0 "build predates HEAD by ${age}s ($(( age / 60 )) min) — rebuild required"
  fi
fi

if [ "${next_owner:-}" = "1000:1000" ]; then
  check "artifact writable by runtime uid" 1 "owner=$next_owner"
else
  check "artifact writable by runtime uid" 0 "owner=${next_owner:-?} but runtime runs as uid 1000 — causes EACCES on .next/server/route-cache"
fi

if [ -f "$AUTH" ]; then
  say "INFO  dirty authorization file present: $(stat -c '%U:%G %a' "$AUTH") binding=[$(tr -s '[:space:]' ' ' < "$AUTH")]"
else
  say "INFO  no dirty authorization file ($AUTH)"
fi

say "dirty_entries=${dirty:-?}"
say "-- guard verdict --"
/opt/octa/scripts/erp-build-guard.sh 2>&1 | tail -3
say "diagnostic_rc=$rc"
exit "$rc"
