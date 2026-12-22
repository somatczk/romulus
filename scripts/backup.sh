#!/bin/bash
set -euo pipefail
export PATH="$PATH:/usr/local/bin"
export RESTIC_CACHE_DIR=/var/cache/restic

# Daily backup script: database dumps + restic backup
# Runs at 3:00 AM via cron

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/env.sh" RESTIC_PASSWORD TEAMSPEAK_DB_PASSWORD

BACKUP_DIR="${APPDATA}/backups"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
METRICS_DIR="/var/lib/node_exporter/textfile_collector"
START_TIME=$(date +%s)

export RESTIC_REPOSITORY="${HDD}/backups/restic-repo"
export RESTIC_PASSWORD="${RESTIC_PASSWORD}"

# the dumps hold user data and password hashes
install -d -m 700 "${BACKUP_DIR}/db-dumps"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"
}

write_metrics() {
    local success="$1"
    local duration=$(( $(date +%s) - START_TIME ))
    local now
    now=$(date +%s)
    local tmpfile="${METRICS_DIR}/backup.prom.$$"
    mkdir -p "${METRICS_DIR}"
    cat > "${tmpfile}" <<PROM
# HELP homelab_backup_success Whether the last backup succeeded (1=success, 0=failure).
# TYPE homelab_backup_success gauge
homelab_backup_success ${success}
# HELP homelab_backup_duration_seconds Duration of the last backup run in seconds.
# TYPE homelab_backup_duration_seconds gauge
homelab_backup_duration_seconds ${duration}
# HELP homelab_backup_last_run_timestamp Unix timestamp of the last backup run.
# TYPE homelab_backup_last_run_timestamp gauge
homelab_backup_last_run_timestamp ${now}
PROM
    mv "${tmpfile}" "${METRICS_DIR}/backup.prom"
}

cleanup() {
    local exit_code=$?
    if [ ${exit_code} -ne 0 ]; then
        log "ERROR: Backup failed with exit code ${exit_code}"
        notify "Backup FAILED" "Backup failed at $(date). Check /var/log/homelab/backup.log for details." "urgent"
        write_metrics 0
    fi
}
trap cleanup EXIT

log "Starting backup..."

# Database dumps
log "Dumping Nextcloud database..."
docker exec nextcloud-db pg_dump -U nextcloud nextcloud \
    > "${BACKUP_DIR}/db-dumps/nextcloud_${TIMESTAMP}.sql"
# the app logs in as oc_admin, a role the installer created: pg_dump leaves it out. Load this file first.
docker exec nextcloud-db pg_dumpall -U nextcloud --roles-only \
    > "${BACKUP_DIR}/db-dumps/nextcloud-roles_${TIMESTAMP}.sql"
log "Nextcloud database dump complete"

log "Dumping Immich database..."
docker exec immich-db pg_dump -U immich immich \
    > "${BACKUP_DIR}/db-dumps/immich_${TIMESTAMP}.sql"
log "Immich database dump complete"

log "Dumping TeamSpeak database..."
docker exec teamspeak-db mariadb-dump -u teamspeak -p"${TEAMSPEAK_DB_PASSWORD}" teamspeak \
    > "${BACKUP_DIR}/db-dumps/teamspeak_${TIMESTAMP}.sql"
log "TeamSpeak database dump complete"

log "Dumping Authentik database..."
docker exec authentik-postgresql pg_dump -U authentik authentik \
    > "${BACKUP_DIR}/db-dumps/authentik_${TIMESTAMP}.sql"
log "Authentik database dump complete"

log "Dumping Hydra database..."
base="${BACKUP_DIR}/db-dumps/hydra_${TIMESTAMP}"
hydra_versions() {
    docker exec hydra-timescaledb psql -X -U hydra -d hydra -v ON_ERROR_STOP=1 -At -F ' ' -c \
        "SELECT current_setting('server_version_num'), extversion FROM pg_extension WHERE extname = 'timescaledb'"
}
versions=$(hydra_versions)
[[ $versions =~ ^[0-9]{6}\ [0-9]+\.[0-9]+\.[0-9]+$ ]] || { log "ERROR: missing Hydra database versions"; exit 1; }
# counted just before the dump; restore-test.sh expects at least these rows back
docker exec hydra-timescaledb psql -X -U hydra -d hydra -v ON_ERROR_STOP=1 -At -F ' ' -c \
    "SELECT 'ts.ohlcv_1m', count(*) FROM ts.ohlcv_1m UNION ALL SELECT 'trading_sessions', count(*) FROM trading_sessions" \
    > "${base}.counts"
docker exec hydra-timescaledb pg_dump -Fc -U hydra hydra > "${base}.dump.tmp"
[[ $(hydra_versions) == "$versions" ]] || { log "ERROR: Hydra versions changed during dump"; exit 1; }
printf '%s\n' "$versions" > "${base}.versions"
mv "${base}.dump.tmp" "${base}.dump"
log "Hydra database dump complete"

# Clean up old database dumps (keep last 7)
find "${BACKUP_DIR}/db-dumps" \( -name "*.sql" -o -name "*.dump" -o -name "*.counts" -o -name 'hydra_*.versions' -o -name 'hydra_*.dump.tmp' \) -mtime +7 -delete

# Initialize restic repo if needed
if ! restic snapshots &>/dev/null; then
    log "Initializing restic repository..."
    restic init
fi

# Restic backup
log "Starting restic backup of ${APPDATA}..."
restic backup "${APPDATA}" \
    --exclude="${APPDATA}/*/cache" \
    --exclude="${APPDATA}/*/Cache" \
    --exclude="${APPDATA}/**/logs" \
    --exclude="${APPDATA}/hydra/timescaledb" \
    --exclude="${APPDATA}/productivity/nextcloud-db" \
    --exclude="${APPDATA}/productivity/immich/db" \
    --exclude="${APPDATA}/security/authentik/postgresql" \
    --exclude="${APPDATA}/utilities/teamspeak-db" \
    --tag "scheduled" \
    --verbose 2>&1
log "Restic backup complete"

# Apply retention policy
log "Applying retention policy..."
restic forget \
    --keep-daily 7 \
    --keep-weekly 4 \
    --keep-monthly 6 \
    --keep-yearly 1 \
    --prune \
    --verbose 2>&1
log "Retention policy applied"

# Get stats for notification
SNAPSHOT_COUNT=$(restic snapshots --json | jq length)
REPO_SIZE=$(restic stats --json | jq -r '.total_size' | numfmt --to=iec 2>/dev/null || echo "unknown")

write_metrics 1

log "Backup completed successfully"
notify "Backup OK" "Backup completed at $(date). Snapshots: ${SNAPSHOT_COUNT}, Repo size: ${REPO_SIZE}" "low"
