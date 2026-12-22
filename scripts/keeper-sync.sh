#!/usr/bin/env bash
# Cron, every 5 minutes (install-crons.sh): keeps ${APPDATA}/keeper equal to keeper/ on main of its private repo.
# The repo's address and its read-only deploy key come from 1Password (keeper item) through bootstrap.sh.
# The job starts a new node for every run, so new code is live at the next hourly run without a restart.
# A commit that does not install or load is not deployed; KeeperSyncStale reports it.
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 022
source "$(dirname "${BASH_SOURCE[0]}")/../stacks/host.env"
DOCO=/DATA/doco-cd
SRC=/DATA/cache/keeper.git
DEST="${APPDATA}/keeper"
METRICS_DIR="/var/lib/node_exporter/textfile_collector"

exec 9>/run/keeper-sync.lock
flock -n 9 || exit 0

[[ -d $SRC ]] || git init -q --bare "$SRC"
export GIT_SSH_COMMAND="ssh -i $DOCO/keeper-key -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 -o UserKnownHostsFile=$DOCO/github-known-hosts -o StrictHostKeyChecking=yes"
timeout 120 git -C "$SRC" fetch -q --depth 1 "$(<"$DOCO/keeper-repo")" main
tree=$(git -C "$SRC" rev-parse --verify "FETCH_HEAD:keeper")

if [[ $(cat "$DEST/.tree" 2>/dev/null) != "$tree" ]]; then
    work=$(mktemp -d)
    err=$(mktemp)
    trap 'rm -rf "$work" "$err"' EXIT
    chmod 755 "$work"
    git -C "$SRC" archive "$tree" | tar -x --no-same-permissions -C "$work"
    # root writes into this folder below; a link from the repo could point that anywhere on the host
    [[ -z $(find "$work" -type l -print -quit) ]] || { echo "$(date '+%F %T') the repo contains a symlink, not deployed"; exit 1; }
    box=(docker run --rm --cap-drop ALL --security-opt no-new-privileges -v "$work:/app" -w /app)
    "${box[@]}" keeper-keeper npm ci --omit=dev --ignore-scripts --no-audit --no-fund --loglevel=error
    # without settings both scripts exit 2, which they only reach once every import has loaded
    for f in keeper.mjs status.mjs; do
        rc=0
        "${box[@]}" --network none --user 1000:1000 keeper-keeper node "$f" >/dev/null 2>"$err" || rc=$?
        (( rc == 2 )) || { echo "$(date '+%F %T') $f does not load (exit $rc), not deployed:"; cat "$err"; exit 1; }
    done
    rm -rf "$work/.tree"
    echo "$tree" > "$work/.tree"
    rsync -rlt --delete --delay-updates --chmod=D755,F644 "$work/" "$DEST/"
    echo "$(date '+%F %T') deployed $(git -C "$SRC" rev-parse --short FETCH_HEAD)"
fi

tmpfile="${METRICS_DIR}/keeper-sync.prom.$$"
mkdir -p "${METRICS_DIR}"
cat > "${tmpfile}" <<PROM
# HELP homelab_keeper_sync_timestamp Unix timestamp of the last sync that left the keeper on its repo's main.
# TYPE homelab_keeper_sync_timestamp gauge
homelab_keeper_sync_timestamp $(date +%s)
PROM
mv "${tmpfile}" "${METRICS_DIR}/keeper-sync.prom"
