#!/usr/bin/env bash
# Read-only deep storage audit for octa-host (VM 238). No mutations.
# Every step is time-bounded; missing output = incomplete data, not "empty".
set -uo pipefail
OUT=/opt/octa/backups/upgrade-20261209/audit-storage-$(TZ=Asia/Jakarta date +%Y%m%dT%H%M%S)
mkdir -p "$OUT"; chmod 700 "$OUT"
say(){ printf '\n===== %s =====\n' "$*"; }

say "IDENTITY/TIME"; TZ=Asia/Jakarta date "+%F %T %Z"; hostname; systemd-detect-virt
say "FILESYSTEMS"; df -hT; df -B1 / | tail -1; df -i / | tail -1

say "MOUNTS (real, non-virtual)"
findmnt -rno TARGET,SOURCE,FSTYPE | grep -vE '^/(proc|sys|dev|run)' | head -40

say "MAJOR TREES du -x (bounded per step)"
for d in /opt /var /root /usr /etc /home /srv /tmp; do
  printf '%-8s ' "$d"; timeout 200 du -xsh "$d" 2>/dev/null || echo "TIMEOUT_OR_ERR"
done

say "DOCKER ROOT ACCOUNTING"
for d in /var/lib/docker /var/lib/containerd /var/lib/docker/overlay2 /var/lib/docker/rootfs /var/lib/docker/volumes; do
  printf '%-36s ' "$d"; timeout 200 du -xsh "$d" 2>/dev/null || echo "TIMEOUT_OR_ERR"
done
docker system df
docker system df -v 2>/dev/null | sed -n '1,40p'

say "/opt/octa depth-1"
timeout 200 du -x -B1 --max-depth=1 /opt/octa 2>/dev/null | sort -nr | head -25
say "/opt/octa/data depth-1"
timeout 200 du -x -B1 --max-depth=1 /opt/octa/data 2>/dev/null | sort -nr | head -25
say "/opt/octa/data/hermes depth-1"
timeout 200 du -x -B1 --max-depth=1 /opt/octa/data/hermes 2>/dev/null | sort -nr | head -30

say "DELETED-BUT-OPEN FILES (space held by running processes)"
if command -v lsof >/dev/null 2>&1; then
  lsof +L1 2>/dev/null | awk '$7>10000000{print $7, $1, $2, $NF}' | sort -nr | head -25
  echo "--- total held bytes (approx) ---"
  lsof +L1 2>/dev/null | awk 'NR>1 && $7 ~ /^[0-9]+$/ {s+=$7} END{print s+0}'
else
  echo "lsof not installed"
fi

say "LARGE FILES >100M under /opt (excluding docker overlay/rootfs)"
timeout 300 find /opt -xdev -type f -size +100M \
  -not -path '*/var/lib/docker/*' -printf '%s\t%TY-%Tm-%Td %TH:%TM\t%p\n' 2>/dev/null | sort -nr | head -60

say "LARGE FILES >100M under /var (excluding docker overlay/rootfs)"
timeout 300 find /var -xdev -type f -size +100M \
  -not -path '*/lib/docker/rootfs/*' -not -path '*/lib/docker/overlay2/*' \
  -printf '%s\t%TY-%Tm-%Td %TH:%TM\t%p\n' 2>/dev/null | sort -nr | head -40

say "CACHE / SNAPSHOT / BACKUP HOTSPOTS"
for p in \
  /opt/octa/backups /opt/octa/data/hermes/state-snapshots /opt/octa/data/hermes/installs \
  /opt/octa/data/hermes/cache /opt/octa/data/hermes/.npm /opt/octa/data/hermes/.cache \
  /opt/octa/data/hermes/assets /opt/octa/data/hermes/home /opt/octa/data/hermes/tools \
  /opt/octa/data/hermes/backups /opt/octa/data/hermes/logs /opt/octa/data/hermes/.agents \
  /opt/octa/workspace /opt/data/cache /opt/data/profiles ; do
  printf '%-52s ' "$p"; timeout 120 du -xsh "$p" 2>/dev/null || echo "TIMEOUT_OR_ERR"
done

say "PROFILE TREES depth-1"
timeout 240 du -x -B1 --max-depth=1 /opt/data/profiles 2>/dev/null | sort -nr | head -25

say "PROFILE CACHE/SCRATCH HOTSPOTS"
timeout 240 find /opt/data/profiles -xdev -maxdepth 4 -type d \
  \( -name 'cache' -o -name 'scratch' -o -name '.cache' -o -name 'venv' -o -name 'node_modules' -o -name 'skills-*' \) \
  -printf '%p\n' 2>/dev/null | while read -r d; do printf '%s\t' "$(timeout 40 du -x -B1 -s "$d" 2>/dev/null | cut -f1)"; echo "$d"; done | sort -nr | head -40

say "DOCKER IMAGES (with digests)"
docker images --digests --no-trunc --format '{{.Repository}}:{{.Tag}}|{{.ID}}|{{.Size}}|{{.CreatedSince}}' | sort

say "DOCKER VOLUMES"
docker volume ls
docker system df -v | sed -n '/Local Volumes space usage:/,$p' | head -20

say "STATE-SNAPSHOTS CONTENTS"
ls -lht /opt/octa/data/hermes/state-snapshots/ 2>/dev/null

say "BACKUPS TREE depth-1"
timeout 120 du -x -B1 --max-depth=1 /opt/octa/backups 2>/dev/null | sort -nr | head -35

say "OLD DUMPS IN upgrade-20261209"
find /opt/octa/backups/upgrade-20261209 -type f -printf '%s\t%TY-%Tm-%Td %TH:%TM\t%p\n' 2>/dev/null | sort -nr | head -25

say "DONE"
echo "AUDIT_DIR=$OUT"
