#!/usr/bin/env bash
# Cron, every minute (install-crons.sh): does the gateway in front of this machine answer, with a valid certificate?
# Any HTTP status counts: an app that is down behind it has its own alerts.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../stacks/host.env"
METRICS_DIR="/var/lib/node_exporter/textfile_collector"

code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' --resolve "sso.${DOMAIN}:443:${EDGE_IP:?}" "https://sso.${DOMAIN}/-/health/live/")
up=0
[[ $code != 000 ]] && up=1

tmpfile="${METRICS_DIR}/gateway.prom.$$"
mkdir -p "${METRICS_DIR}"
cat > "${tmpfile}" <<PROM
# HELP homelab_gateway_up Whether the gateway answered the last probe with a valid certificate (1=yes, 0=no).
# TYPE homelab_gateway_up gauge
homelab_gateway_up ${up}
# HELP homelab_gateway_probe_timestamp Unix timestamp of the last gateway probe.
# TYPE homelab_gateway_probe_timestamp gauge
homelab_gateway_probe_timestamp $(date +%s)
PROM
mv "${tmpfile}" "${METRICS_DIR}/gateway.prom"
