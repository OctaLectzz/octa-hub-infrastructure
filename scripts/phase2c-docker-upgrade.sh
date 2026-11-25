#!/usr/bin/env bash
set -uo pipefail
TS=$(TZ=Asia/Jakarta date +%Y%m%dT%H%M%S)
LOG=/opt/octa/logs/phase2c-docker-upgrade-$TS.log
mkdir -p /opt/octa/logs
log(){ printf '[%s] %s\n' "$(TZ=Asia/Jakarta date '+%F %T %Z')" "$*"; }
{
 log "START Docker Engine upgrade to 29.10.0/containerd 2.4.2-4"
 log "ERP guard preflight:"
 /opt/octa/scripts/erp-build-guard.sh || { log "FAIL ERP guard; abort before apt"; exit 10; }
 log "Docker baseline: $(docker version --format 'client={{.Client.Version}} server={{.Server.Version}}')"
 log "Containerd baseline: $(containerd --version)"
 log "APT candidates: $(apt-cache policy docker-ce containerd.io | awk '/Installed:|Candidate:/ {printf "%s ", $0}')"
 export DEBIAN_FRONTEND=noninteractive
 apt-get -y --only-upgrade \
   -o Dpkg::Options::=--force-confdef \
   -o Dpkg::Options::=--force-confold \
   install containerd.io docker-ce-cli docker-ce-rootless-extras docker-ce
 rc=$?
 log "apt_exit=$rc"
 log "Docker after: $(docker version --format 'client={{.Client.Version}} server={{.Server.Version}}' 2>&1)"
 log "Containerd after: $(containerd --version 2>&1)"
 log "Services: docker=$(systemctl is-active docker) containerd=$(systemctl is-active containerd)"
 log "ERP: $(systemctl is-active erp-next-server 2>&1)"
 log "END rc=$rc"
 exit "$rc"
} 2>&1 | tee -a "$LOG"
