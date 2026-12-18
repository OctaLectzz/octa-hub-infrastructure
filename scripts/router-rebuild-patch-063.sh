#!/usr/bin/env bash
set -euo pipefail
LOG=/opt/octa/logs/router-build-patch-063.log
exec > >(tee -a "$LOG") 2>&1
echo "[$(TZ=Asia/Jakarta date "+%F %T %Z")] START docker build octa-local/9router-chromium:0.6.3"
docker build -t octa-local/9router-chromium:0.6.3 /opt/octa/stacks/router
echo "[$(TZ=Asia/Jakarta date "+%F %T %Z")] BUILD_OK; running cutover"
/opt/octa/scripts/router-cutover-chromium.sh 0.6.3
echo "[$(TZ=Asia/Jakarta date "+%F %T %Z")] ALL_DONE"
