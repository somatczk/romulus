#!/usr/bin/env bash
set -euo pipefail

dump=${1:?usage: restore-hydra.sh hydra_TIMESTAMP.dump}
base=${dump%.dump}
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
[[ $dump == *.dump && -s $dump ]] || fail 'missing Hydra dump'
[[ -s $base.versions ]] || fail 'missing .versions; verify the source versions before restoring a legacy dump'
[[ -s $base.counts ]] || fail 'missing .counts'
versions=$(<"$base.versions")
[[ $versions =~ ^([1-9][0-9])[0-9]{4}\ ([0-9]+\.[0-9]+\.[0-9]+)$ ]] || fail 'invalid .versions'
pg=${BASH_REMATCH[1]}
ts=${BASH_REMATCH[2]}
img="timescale/timescaledb:${ts}-pg${pg}"
printf 'Restoring %s into an isolated %s (source: %s)\n' "${dump##*/}" "$img" "$versions"
cid=$(docker run --rm -d --network none -e POSTGRES_PASSWORD=restore-test "$img")
trap 'docker rm -fv "$cid" >/dev/null 2>&1 || true' EXIT
# TCP only answers once the entrypoint's init server has handed over to the real one
for i in $(seq 1 120); do
    docker exec "$cid" pg_isready -q -h 127.0.0.1 -U postgres && break
    [[ $i != 120 ]] || fail 'throwaway TimescaleDB not ready in 120s'
    sleep 1
done
docker exec "$cid" createdb -U postgres -T template0 hydra
hsql() { docker exec "$cid" psql -X -U postgres -d hydra -v ON_ERROR_STOP=1 -At -c "$1"; }
hsql "CREATE EXTENSION timescaledb VERSION '$ts'" >/dev/null
check_version() {
    local actual
    actual=$(hsql "SELECT current_setting('server_version_num')::int / 10000, extversion FROM pg_extension WHERE extname='timescaledb'")
    [[ $actual == "$pg|$ts" ]] || fail "expected $pg|$ts, got $actual"
}
check_version
hsql 'SELECT timescaledb_pre_restore()' >/dev/null
docker exec -i "$cid" pg_restore -U postgres -d hydra --exit-on-error --no-owner --no-privileges < "$dump"
hsql 'SELECT timescaledb_post_restore()' >/dev/null
check_version
version=$(hsql 'SELECT version_num FROM alembic_version')
[[ -n $version && $version != *$'\n'* ]] || fail 'alembic_version must hold one row'
printf 'OK: alembic_version %s\n' "$version"
seen=' '
while read -r table want; do
    [[ $table == ts.ohlcv_1m || $table == trading_sessions ]] || fail 'unexpected table in .counts'
    [[ $seen != *" $table "* && $want =~ ^[0-9]+$ ]] || fail 'invalid row in .counts'
    seen+="$table "
    got=$(hsql "SELECT count(*) FROM $table")
    [[ $got =~ ^[0-9]+$ && $got -ge $want ]] || fail "$table restored $got rows, expected at least $want"
    printf 'OK: %s restored %s rows (%s counted at dump time)\n' "$table" "$got" "$want"
done < "$base.counts"
[[ $seen == *' ts.ohlcv_1m '* && $seen == *' trading_sessions '* ]] || fail 'incomplete .counts'
