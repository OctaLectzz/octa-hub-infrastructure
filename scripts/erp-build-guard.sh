#!/usr/bin/env bash
set -euo pipefail
CONTAINER=code-server
AUTH=/etc/erp-build-allow-dirty
printf '[%s] erp-build-guard: checking artifact provenance\n' "$(date -Is)"
report=$(docker exec --user 1000 "$CONTAINER" bash -lc '
  set -euo pipefail
  cd /home/coder/syailendra-group/projects/syailendra-erp
  test -s .next/BUILD_ID || { echo "FAIL missing-BUILD_ID"; exit 1; }
  test -s .next/BUILD_COMMIT || { echo "FAIL missing-BUILD_COMMIT"; exit 1; }
  test -s .next/BUILD_INPUT_SHA256 || { echo "FAIL missing-BUILD_INPUT_SHA256"; exit 1; }
  head=$(git rev-parse HEAD)
  marker=$(tr -d "[:space:]" < .next/BUILD_COMMIT)
  build_id=$(tr -d "[:space:]" < .next/BUILD_ID)
  dirty=$(git status --porcelain | wc -l | tr -d " ")
  if [ "$marker" = "$head" ]; then mode=clean
  elif [ "$marker" = "DIRTY:$head" ]; then mode=dirty
  else echo "FAIL marker-unrecognised"; exit 1; fi
  current=$( { find src -type f -print0; if [ -d public ]; then find public -type f -print0; fi; for extra in package.json package-lock.json pnpm-lock.yaml yarn.lock next.config.ts next.config.js next.config.mjs tsconfig.json postcss.config.mjs postcss.config.js eslint.config.mjs eslint.config.js .env.local; do [ -f "$extra" ] && printf "%s\0" "$extra"; done; } | sort -zu | xargs -0 -r sha256sum | sha256sum | cut -d " " -f1)
  expected=$(tr -d "[:space:]" < .next/BUILD_INPUT_SHA256)
  [ "$current" = "$expected" ] || { echo "FAIL build-input-fingerprint-mismatch"; exit 1; }
  build_epoch=$(stat -c %Y .next/BUILD_ID); head_epoch=$(git log -1 --format=%ct HEAD)
  [ "$build_epoch" -ge "$head_epoch" ] || { echo "FAIL build-predates-head"; exit 1; }
  echo "OK $mode $head $build_id $dirty"
') 2>&1 || { echo "$report"; exit 1; }
echo "REPORT $report"
read -r _ mode head build_id dirty <<< "$report"
if [ "$mode" = clean ] && [ "$dirty" != "0" ]; then echo "FAIL dirty-tree-with-clean-marker"; exit 1; fi
if [ "$mode" = dirty ]; then
  [ -f "$AUTH" ] || { echo "FAIL dirty-build-not-authorized"; exit 1; }
  perms=$(stat -c %U:%G:%a "$AUTH"); [ "$perms" = "root:root:600" ] || { echo "FAIL auth-file-perms=$perms"; exit 1; }
  got=$(tr -s "[:space:]" " " < "$AUTH" | sed "s/ $//")
  [ "$got" = "$head $build_id" ] || { echo "FAIL auth-file-does-not-bind-artifact"; exit 1; }
  echo "AUTHORIZED one-shot dirty artifact build_id=$build_id"
fi
printf '[%s] erp-build-guard: passed\n' "$(date -Is)"
