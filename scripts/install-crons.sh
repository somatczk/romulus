#!/bin/bash
set -euo pipefail

# Install all crontab entries for homelab automation
# Run once to set up the schedule

SCRIPTS_DIR="/DATA/stacks/scripts"
# LAN_IP, LAN_CIDR, ROUTER_IP, DOMAIN, SSD, HDD
source "${SCRIPTS_DIR}/../stacks/host.env"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"
}

# Define cron entries
CRON_ENTRIES=(
    "*/5 * * * * ${SCRIPTS_DIR}/hardening-firewall.sh >> /var/log/homelab/firewall.log 2>&1"
    "0 3 * * * ${SCRIPTS_DIR}/backup.sh >> /var/log/homelab/backup.log 2>&1"
    "0 6 1 * * ${SCRIPTS_DIR}/restore-test.sh >> /var/log/homelab/restore-test.log 2>&1"
    "0 5 * * 3 /bin/bash -c 'export PATH=\$PATH:/usr/local/bin RESTIC_CACHE_DIR=/var/cache/restic && source /DATA/stacks/scripts/lib/env.sh RESTIC_PASSWORD && export RESTIC_REPOSITORY=${HDD}/backups/restic-repo && restic check' >> /var/log/homelab/restic-check.log 2>&1"
    "0 3 * * 0 docker image prune -af --filter until=168h >> /var/log/homelab/docker-cleanup.log 2>&1; docker builder prune -af --filter until=168h >> /var/log/homelab/docker-cleanup.log 2>&1"
)
# only where the disks are btrfs; every other filesystem relies on restic alone
if [[ $(stat -f -c %T "${SSD}" 2>/dev/null) == btrfs && -d /mnt/btrfs-ssd ]]; then
    CRON_ENTRIES+=(
        "0 * * * * ${SCRIPTS_DIR}/btrfs-snapshot.sh ssd >> /var/log/homelab/snapshot-ssd.log 2>&1"
        "0 4 * * * ${SCRIPTS_DIR}/btrfs-snapshot.sh hdd >> /var/log/homelab/snapshot-hdd.log 2>&1"
        "0 5 * * 0 ${SCRIPTS_DIR}/btrfs-maintenance.sh scrub >> /var/log/homelab/maintenance.log 2>&1"
        "0 5 1 * * ${SCRIPTS_DIR}/btrfs-maintenance.sh balance >> /var/log/homelab/maintenance.log 2>&1"
    )
fi
# only on the CI VM's host (scripts/ci-vm/create.sh)
if virsh dominfo romulus-ci >/dev/null 2>&1; then
    CRON_ENTRIES+=("* * * * * ${SCRIPTS_DIR}/ci-vm/probe.sh >> /var/log/homelab/ci-vm-probe.log 2>&1")
fi
if [[ -n ${EDGE_IP:-} ]]; then
    CRON_ENTRIES+=("* * * * * ${SCRIPTS_DIR}/gateway-probe.sh >> /var/log/homelab/gateway-probe.log 2>&1")
fi
# only where bootstrap.sh found the keeper's repo and key in the vault
if [[ -s /DATA/doco-cd/keeper-key && -s /DATA/doco-cd/keeper-repo ]]; then
    CRON_ENTRIES+=("*/5 * * * * ${SCRIPTS_DIR}/keeper-sync.sh >> /var/log/homelab/keeper-sync.log 2>&1")
fi

# Create log directory
mkdir -p /var/log/homelab
install -m 644 "${SCRIPTS_DIR}/logrotate/homelab" /etc/logrotate.d/homelab
install -d -m 700 /var/cache/restic

# Boot-time firewall runs from systemd so it is ordered after Docker (cron @reboot is not).
install -m 644 "${SCRIPTS_DIR}/systemd/homelab-firewall.service" /etc/systemd/system/

# configs/host/etc mirrors /etc: host files nothing else installs; @NAMES@ are filled in from host.env. sshd, sysctl, modprobe and the drop-ins
# take effect at their next reload or boot; the LAN DNS unit is restarted when it changes.
HOST_ETC="${SCRIPTS_DIR}/../configs/host/etc"
LAN_DNS_CHANGED=0
rendered=$(mktemp)
trap 'rm -f "${rendered}"' EXIT
while IFS= read -r -d '' f; do
    dst="/etc/${f#"${HOST_ETC}"/}"
    sed "s|@LAN_IP@|${LAN_IP:?}|g; s|@LAN_CIDR@|${LAN_CIDR:?}|g; s|@ROUTER_IP@|${ROUTER_IP:?}|g; s|@DOMAIN@|${DOMAIN:?}|g" "$f" > "${rendered}"
    cmp -s "${rendered}" "$dst" && continue
    install -D -m 644 "${rendered}" "$dst"
    log "installed ${dst}"
    [[ $dst == */romulus-lan-dns.service ]] && LAN_DNS_CHANGED=1
    # a container that names a profile does not start until it is loaded
    if [[ $dst == /etc/apparmor.d/* ]] && command -v apparmor_parser >/dev/null; then
        apparmor_parser -r "$dst" || log "WARN ${dst} not loaded"
    fi
done < <(find "${HOST_ETC}" -type f -print0)
systemctl daemon-reload
systemctl enable homelab-firewall.service
systemctl enable --now romulus-lan-dns.service || log "WARN romulus-lan-dns not started"
(( LAN_DNS_CHANGED )) && { systemctl restart romulus-lan-dns.service || log "WARN romulus-lan-dns not restarted"; }

# Public NTP servers for timesyncd; restarted only when the drop-in changes.
if ! cmp -s "${SCRIPTS_DIR}/systemd/timesyncd-romulus.conf" /etc/systemd/timesyncd.conf.d/romulus.conf; then
    install -d -m 755 /etc/systemd/timesyncd.conf.d
    install -m 644 "${SCRIPTS_DIR}/systemd/timesyncd-romulus.conf" /etc/systemd/timesyncd.conf.d/romulus.conf
    systemctl try-restart systemd-timesyncd.service || log "WARN systemd-timesyncd not restarted"
fi

# Backup existing crontab
EXISTING_CRON=$(crontab -l 2>/dev/null || true)
if [ -n "${EXISTING_CRON}" ]; then
    log "Backing up existing crontab..."
    echo "${EXISTING_CRON}" > "/tmp/crontab_backup_$(date +%Y%m%d_%H%M%S)"
fi

# Build new crontab: keep existing entries, add ours with markers
MARKER_START="# --- HOMELAB MANAGED START ---"
MARKER_END="# --- HOMELAB MANAGED END ---"

# Remove any existing managed block
CLEAN_CRON=$(echo "${EXISTING_CRON}" | sed "/${MARKER_START}/,/${MARKER_END}/d")
# also drop stray markers and copies of our entries left by an older, broken block
CLEAN_CRON=$(echo "${CLEAN_CRON}" | grep -vxF -e "${MARKER_START}" -e "${MARKER_END}" \
    -f <(printf '%s\n' "${CRON_ENTRIES[@]}") | grep -v 'source /DATA/stacks/stacks/.env' || true)

# Build new crontab
{
    if [ -n "${CLEAN_CRON}" ]; then
        echo "${CLEAN_CRON}"
        echo ""
    fi
    echo "${MARKER_START}"
    for entry in "${CRON_ENTRIES[@]}"; do
        echo "${entry}"
    done
    echo "${MARKER_END}"
} | crontab -

log "Crontab installed successfully. Current entries:"
crontab -l
log ""
log "Schedule summary:"
log "  boot        - Firewall rules (homelab-firewall.service)"
log "  */5 min     - Firewall hardening re-apply"
log "  3:00 daily  - Full backup (DB dumps + restic)"
log "  6:00 1st    - Restore test (monthly, after backup)"
log "  5:00 Wed    - Restic integrity check (weekly)"
log "  3:00 Sun    - Docker image and build cache prune (weekly)"
log "  btrfs snapshots, scrub, balance, the CI VM and gateway probes, keeper sync: only where the machine has them"
