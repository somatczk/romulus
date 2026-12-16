#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
base="$work/hydra_fixture"
cleanup() {
    if [[ -n ${src:-} ]]; then docker rm -fv "$src" >/dev/null 2>&1 || true; fi
    rm -rf "$work"
}
trap cleanup EXIT
restore() { bash "$root/scripts/restore-hydra.sh" "$base.dump"; }
printf 'fixture\n' > "$base.dump"
printf 'ts.ohlcv_1m 1\ntrading_sessions 1\n' > "$base.counts"
if restore 2>/dev/null; then exit 1; fi
printf '160015 not-a-version\n' > "$base.versions"
if restore 2>/dev/null; then exit 1; fi

# Reproduce an older extension running in a newer image.
src=$(docker run --rm -d --network none -e POSTGRES_PASSWORD=fixture timescale/timescaledb:2.31.0-pg16)
for i in $(seq 1 60); do
    docker exec "$src" pg_isready -q -h 127.0.0.1 -U postgres && break
    [[ $i != 60 ]] || exit 1
    sleep 1
done
docker exec "$src" createdb -U postgres -T template0 hydra
docker exec -i "$src" psql -X -U postgres -d hydra -v ON_ERROR_STOP=1 <<'SQL'
CREATE EXTENSION timescaledb VERSION '2.30.2';
CREATE SCHEMA ts;
CREATE TABLE ts.ohlcv_1m (t timestamptz NOT NULL);
SELECT create_hypertable('ts.ohlcv_1m', 't');
INSERT INTO ts.ohlcv_1m VALUES (now());
CREATE TABLE trading_sessions AS SELECT 1 AS id;
CREATE TABLE alembic_version AS SELECT 'fixture' AS version_num;
SQL
docker exec "$src" psql -X -U postgres -d hydra -At -F ' ' -c \
    "SELECT current_setting('server_version_num'), extversion FROM pg_extension WHERE extname='timescaledb'" > "$base.versions"
docker exec "$src" pg_dump -Fc -U postgres hydra > "$base.dump"
restore
printf 'ts.ohlcv_1m 2\ntrading_sessions 1\n' > "$base.counts"
if restore > "$work/log" 2>&1; then exit 1; fi
grep -q 'ts.ohlcv_1m restored 1 rows, expected at least 2' "$work/log"
printf 'Hydra restore and negative cases passed\n'
