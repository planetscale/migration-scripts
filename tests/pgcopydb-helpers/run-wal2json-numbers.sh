#!/bin/bash
# Lab harness for wal2json numbers (check 18) and the run-migration.sh backstop.
# Not a customer-run script. See README.md.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPERS="$(cd "$ROOT/../../pgcopydb-helpers" && pwd)"
OUTPUT="${OUTPUT_DIR:-$ROOT/output}"
IMAGE_BASE="${IMAGE_BASE:-pgcopydb-helpers-w2j}"
PG25_PORT="${PG25_PORT:-25432}"
PG26_PORT="${PG26_PORT:-25433}"
CID25=""
CID26=""

if docker info >/dev/null 2>&1; then
    DOCKER=(docker)
elif sudo docker info >/dev/null 2>&1; then
    DOCKER=(sudo docker)
else
    echo "ERROR: docker is not available" >&2
    exit 1
fi

mkdir -p "$OUTPUT"
: > "$OUTPUT/summary.txt"

cleanup() {
    [ -n "$CID25" ] && "${DOCKER[@]}" rm -f "$CID25" >/dev/null 2>&1 || true
    [ -n "$CID26" ] && "${DOCKER[@]}" rm -f "$CID26" >/dev/null 2>&1 || true
}
trap cleanup EXIT

wait_pg() {
    local port="$1" n=0
    while [ "$n" -lt 60 ]; do
        if psql -h 127.0.0.1 -p "$port" -U postgres -d postgres -c 'SELECT 1' >/dev/null 2>&1; then
            return 0
        fi
        n=$((n + 1))
        sleep 1
    done
    echo "ERROR: postgres on port $port did not become ready" >&2
    return 1
}

load_fixture() {
    local port="$1"
    psql -h 127.0.0.1 -p "$port" -U postgres -d postgres -v ON_ERROR_STOP=1 <<'SQL'
ALTER ROLE postgres WITH REPLICATION;
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname IN ('bigids', 'smallids', 'precise', 'target') AND pid <> pg_backend_pid();
DROP DATABASE IF EXISTS bigids;
DROP DATABASE IF EXISTS smallids;
DROP DATABASE IF EXISTS precise;
DROP DATABASE IF EXISTS target;
CREATE DATABASE bigids;
CREATE DATABASE smallids;
CREATE DATABASE precise;
CREATE DATABASE target;
SQL
    psql -h 127.0.0.1 -p "$port" -U postgres -d bigids -v ON_ERROR_STOP=1 -f "$ROOT/sql/init-big.sql"
    psql -h 127.0.0.1 -p "$port" -U postgres -d smallids -v ON_ERROR_STOP=1 -f "$ROOT/sql/init-small.sql"
    psql -h 127.0.0.1 -p "$port" -U postgres -d precise -v ON_ERROR_STOP=1 -f "$ROOT/sql/init-small.sql" -f "$ROOT/sql/init-precise.sql"
    # Prove we did not ANALYZE: reltuples stays 0 / -1 on a never-analyzed heap.
    psql -h 127.0.0.1 -p "$port" -U postgres -d bigids -c "SELECT relname, reltuples FROM pg_class WHERE relname = 'orders';"
}

write_env() {
    local home="$1" source_uri="$2" target_uri="$3" plugin="$4" extra="${5:-}"
    cat > "$home/.env" <<EOF
export PGCOPYDB_SOURCE_PGURI='${source_uri}'
export PGCOPYDB_TARGET_PGURI='${target_uri}'
export OUTPUT_PLUGIN=${plugin}
export PUBLICATION_NAME=migration_pub
export FILTER_FILE=~/filters.ini
export TABLE_JOBS=1
export INDEX_JOBS=1
export SPLIT_TABLES_LARGER_THAN=0
${extra}
EOF
    chmod 600 "$home/.env"
    cp "$HELPERS/filters.ini" "$home/filters.ini"
}

install_stubs() {
    local home="$1"
    mkdir -p "$home/bin"
    cat > "$home/bin/pgcopydb" <<'EOF'
#!/bin/bash
# Stub: record clone args so tests can assert --wal2json-numeric-as-string.
args_file="${PGCOPYDB_STUB_ARGS:-$HOME/pgcopydb-args.txt}"
printf '%s\n' "$@" > "$args_file"
echo "pgcopydb stub args: $*"
exit 0
EOF
    cat > "$home/bin/sudo" <<'EOF'
#!/bin/bash
# Do not touch the host core_pattern from this harness.
exit 1
EOF
    chmod +x "$home/bin/pgcopydb" "$home/bin/sudo"
}

# Strip ANSI so greps in the report are stable; full colour copy is kept as *.raw.
strip_ansi() {
    sed -E 's/\x1B\[[0-9;]*[mK]//g'
}

run_preflight() {
    local home="$1" out="$2"
    local rc=0
    set +e
    env -i HOME="$home" PATH="$home/bin:/usr/local/bin:/usr/bin:/bin" \
        USER="${USER:-test}" LOGNAME="${LOGNAME:-test}" \
        bash "$HELPERS/preflight-check.sh" > "$out.raw" 2>&1
    rc=$?
    set -e
    strip_ansi < "$out.raw" > "$out"
    echo "$rc" > "$out.exit"
    echo "$rc"
}

run_migration() {
    local home="$1" out="$2"
    local rc=0
    set +e
    env -i HOME="$home" PATH="$home/bin:/usr/local/bin:/usr/bin:/bin" \
        USER="${USER:-test}" LOGNAME="${LOGNAME:-test}" \
        PGCOPYDB_STUB_ARGS="$home/pgcopydb-args.txt" \
        bash "$HELPERS/run-migration.sh" > "$out.raw" 2>&1
    rc=$?
    set -e
    strip_ansi < "$out.raw" > "$out"
    echo "$rc" > "$out.exit"
    if [ -f "$home/pgcopydb-args.txt" ]; then
        cp "$home/pgcopydb-args.txt" "$out.args"
    fi
    echo "$rc"
}

echo "== building images =="
"${DOCKER[@]}" build --build-arg WAL2JSON_TAG=wal2json_2_5 \
    -t "${IMAGE_BASE}:2.5" -f "$ROOT/Dockerfile.wal2json" "$ROOT"
"${DOCKER[@]}" build --build-arg WAL2JSON_TAG=wal2json_2_6 \
    -t "${IMAGE_BASE}:2.6" -f "$ROOT/Dockerfile.wal2json" "$ROOT"

echo "== starting postgres =="
export PGPASSWORD=postgres
export PGUSER=postgres
CID25=$("${DOCKER[@]}" run -d --rm --name w2j-pg25 \
    -e POSTGRES_PASSWORD=postgres \
    -e POSTGRES_HOST_AUTH_METHOD=trust \
    -p "127.0.0.1:${PG25_PORT}:5432" \
    "${IMAGE_BASE}:2.5")
CID26=$("${DOCKER[@]}" run -d --rm --name w2j-pg26 \
    -e POSTGRES_PASSWORD=postgres \
    -e POSTGRES_HOST_AUTH_METHOD=trust \
    -p "127.0.0.1:${PG26_PORT}:5432" \
    "${IMAGE_BASE}:2.6")
wait_pg "$PG25_PORT"
wait_pg "$PG26_PORT"
load_fixture "$PG25_PORT"
load_fixture "$PG26_PORT"

URI25_BIG="postgresql://postgres@127.0.0.1:${PG25_PORT}/bigids"
URI25_SMALL="postgresql://postgres@127.0.0.1:${PG25_PORT}/smallids"
URI25_PRECISE="postgresql://postgres@127.0.0.1:${PG25_PORT}/precise"
URI25_TGT="postgresql://postgres@127.0.0.1:${PG25_PORT}/target"
URI26_BIG="postgresql://postgres@127.0.0.1:${PG26_PORT}/bigids"
URI26_TGT="postgresql://postgres@127.0.0.1:${PG26_PORT}/target"

run_one() {
    local name="$1" plugin="$2" src="$3" tgt="$4" extra="${5:-}"
    local home pre_rc mig_rc
    home=$(mktemp -d "/tmp/w2j-${name}.XXXXXX")
    write_env "$home" "$src" "$tgt" "$plugin" "$extra"
    install_stubs "$home"
    echo ""
    echo "== scenario ${name} (HOME=$home plugin=$plugin) =="
    pre_rc=$(run_preflight "$home" "$OUTPUT/${name}-preflight.txt")
    mig_rc=$(run_migration "$home" "$OUTPUT/${name}-run-migration.txt")
    {
        echo "scenario ${name}: plugin=${plugin}"
        echo "  preflight exit ${pre_rc}"
        grep -E '\[(PASS|WARN|FAIL)\] wal2json numbers' "$OUTPUT/${name}-preflight.txt" || true
        echo "  run-migration exit ${mig_rc}"
        grep -E 'ERROR: wal2json|WARN: wal2json|wal2json check:|Plugin:|Publication:|not starting' \
            "$OUTPUT/${name}-run-migration.txt" || true
        if [ -f "$OUTPUT/${name}-run-migration.txt.args" ]; then
            echo "  stub args: $(tr '\n' ' ' < "$OUTPUT/${name}-run-migration.txt.args")"
        fi
        echo ""
    } | tee -a "$OUTPUT/summary.txt"
}

run_one A wal2json "$URI25_BIG" "$URI25_TGT"
run_one B wal2json "$URI26_BIG" "$URI26_TGT"
run_one C wal2json "$URI25_SMALL" "$URI25_TGT"
run_one D pgoutput "$URI26_BIG" "$URI26_TGT"
run_one E wal2json "$URI25_PRECISE" "$URI25_TGT"

# F/G: an open transaction holding an xid makes the probe time out on wal2json 2.6.
psql -h 127.0.0.1 -p "$PG26_PORT" -U postgres -d bigids -c "SELECT txid_current(), pg_sleep(600) /* w2j-holder */" >/dev/null 2>&1 &
HOLDER=$!
n=0
until [ "$(psql -h 127.0.0.1 -p "$PG26_PORT" -U postgres -d postgres -Atc "SELECT count(*) FROM pg_stat_activity WHERE query LIKE '%w2j-holder%' AND backend_xid IS NOT NULL AND pid <> pg_backend_pid()")" = "1" ]; do
    n=$((n + 1)); [ "$n" -lt 50 ] || { echo "ERROR: holder transaction did not start" >&2; exit 1; }
    sleep 0.2
done
run_one F wal2json "$URI26_BIG" "$URI26_TGT" "export WAL2JSON_PROBE_TIMEOUT=2"
run_one G wal2json "$URI26_BIG" "$URI26_TGT" "export WAL2JSON_PROBE_TIMEOUT=2
export WAL2JSON_NUMERIC_AS_STRING=yes"
psql -h 127.0.0.1 -p "$PG26_PORT" -U postgres -d postgres -Atc "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE query LIKE '%w2j-holder%' AND pid <> pg_backend_pid()" >/dev/null
wait "$HOLDER" 2>/dev/null || true

# H/I/J: probe times out on wal2json 2.5 (version unknown) with WAL2JSON_NUMERIC_AS_STRING=no, so the scan decides.
hold_25() { # $1 db  $2 SQL run inside the held transaction
    psql -h 127.0.0.1 -p "$PG25_PORT" -U postgres -d "$1" -c "BEGIN; SELECT txid_current(); $2 SELECT pg_sleep(600) /* w2j-holder25 */; COMMIT;" >/dev/null 2>&1 &
    HOLDER=$!
    n=0
    until [ "$(psql -h 127.0.0.1 -p "$PG25_PORT" -U postgres -d postgres -Atc "SELECT count(*) FROM pg_stat_activity WHERE query LIKE '%w2j-holder25%' AND backend_xid IS NOT NULL AND pid <> pg_backend_pid()")" = "1" ]; do
        n=$((n + 1)); [ "$n" -lt 50 ] || { echo "ERROR: holder transaction did not start" >&2; exit 1; }
        sleep 0.2
    done
}
unhold_25() {
    psql -h 127.0.0.1 -p "$PG25_PORT" -U postgres -d postgres -Atc "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE query LIKE '%w2j-holder25%' AND pid <> pg_backend_pid()" >/dev/null
    wait "$HOLDER" 2>/dev/null || true
}
NO_TIMEOUT="export WAL2JSON_PROBE_TIMEOUT=2
export WAL2JSON_NUMERIC_AS_STRING=no"
hold_25 postgres ""
run_one H wal2json "$URI25_BIG" "$URI25_TGT" "$NO_TIMEOUT"
run_one I wal2json "$URI25_SMALL" "$URI25_TGT" "$NO_TIMEOUT"
unhold_25
# J: the holder also locks the table, so the column scan hits its lock_timeout.
hold_25 bigids "LOCK TABLE billing.orders IN ACCESS EXCLUSIVE MODE;"
run_one J wal2json "$URI25_BIG" "$URI25_TGT" "$NO_TIMEOUT"
unhold_25

assert_exit() {
    local file="$1" want="$2" label="$3" got
    got=$(cat "$file")
    if [ "$got" != "$want" ]; then
        echo "ASSERT FAIL ${label}: exit ${got}, want ${want}" >&2
        return 1
    fi
}
assert_grep() {
    local file="$1" pat="$2" label="$3"
    if ! grep -qE "$pat" "$file"; then
        echo "ASSERT FAIL ${label}: no match for ${pat} in ${file}" >&2
        return 1
    fi
}
assert_no_grep() {
    local file="$1" pat="$2" label="$3"
    if grep -qE "$pat" "$file"; then
        echo "ASSERT FAIL ${label}: unexpected ${pat} in ${file}" >&2
        return 1
    fi
}

echo "== asserting =="
assert_exit "$OUTPUT/A-preflight.txt.exit" 1 "A preflight"
assert_exit "$OUTPUT/A-run-migration.txt.exit" 1 "A run-migration"
assert_grep "$OUTPUT/A-preflight.txt" '\[FAIL\] wal2json numbers' "A FAIL"
assert_grep "$OUTPUT/A-preflight.txt" 'billing\.orders\.id max 2083990622404087460' "A example col"
assert_grep "$OUTPUT/A-run-migration.txt" 'not starting the migration' "A stopped"
[ ! -f "$OUTPUT/A-run-migration.txt.args" ] || { echo "ASSERT FAIL A: copy started" >&2; exit 1; }

assert_exit "$OUTPUT/B-preflight.txt.exit" 0 "B preflight"
assert_exit "$OUTPUT/B-run-migration.txt.exit" 0 "B run-migration"
assert_grep "$OUTPUT/B-preflight.txt" '\[PASS\] wal2json numbers.*wal2json 2\.6\+' "B PASS"
assert_grep "$OUTPUT/B-run-migration.txt.args" 'wal2json-numeric-as-string' "B flag"
assert_no_grep "$OUTPUT/B-run-migration.txt" '^Publication:' "B no Publication"

assert_exit "$OUTPUT/C-preflight.txt.exit" 0 "C preflight"
assert_exit "$OUTPUT/C-run-migration.txt.exit" 0 "C run-migration"
assert_grep "$OUTPUT/C-preflight.txt" '\[WARN\] wal2json numbers' "C WARN"
assert_no_grep "$OUTPUT/C-run-migration.txt.args" 'wal2json-numeric-as-string' "C no flag"

assert_exit "$OUTPUT/D-preflight.txt.exit" 0 "D preflight"
assert_exit "$OUTPUT/D-run-migration.txt.exit" 0 "D run-migration"
assert_grep "$OUTPUT/D-preflight.txt" '\[PASS\] wal2json numbers.*pgoutput' "D PASS"
assert_grep "$OUTPUT/D-run-migration.txt" '^Publication: migration_pub' "D Publication"
assert_no_grep "$OUTPUT/D-run-migration.txt.args" 'wal2json-numeric-as-string' "D no flag"

assert_exit "$OUTPUT/E-preflight.txt.exit" 1 "E preflight"
assert_exit "$OUTPUT/E-run-migration.txt.exit" 1 "E run-migration"
assert_grep "$OUTPUT/E-preflight.txt" '\[FAIL\] wal2json numbers.*billing\.prices\.amount is numeric\(38,18\)' "E FAIL names the column"
[ ! -f "$OUTPUT/E-run-migration.txt.args" ] || { echo "ASSERT FAIL E: copy started" >&2; exit 1; }

assert_exit "$OUTPUT/F-preflight.txt.exit" 1 "F preflight"
assert_exit "$OUTPUT/F-run-migration.txt.exit" 1 "F run-migration"
assert_grep "$OUTPUT/F-run-migration.txt" 'timed out after 2s.*Oldest open transaction: pid [0-9]+' "F names the holder"
assert_grep "$OUTPUT/F-run-migration.txt" 'WAL2JSON_NUMERIC_AS_STRING=yes \(2\.6\+\) or no' "F override hint"
[ ! -f "$OUTPUT/F-run-migration.txt.args" ] || { echo "ASSERT FAIL F: copy started" >&2; exit 1; }

assert_exit "$OUTPUT/G-preflight.txt.exit" 0 "G preflight"
assert_exit "$OUTPUT/G-run-migration.txt.exit" 0 "G run-migration"
assert_grep "$OUTPUT/G-preflight.txt" '\[WARN\] wal2json numbers.*WAL2JSON_NUMERIC_AS_STRING=yes' "G WARN"
assert_grep "$OUTPUT/G-run-migration.txt.args" 'wal2json-numeric-as-string' "G keeps the flag"

assert_exit "$OUTPUT/H-preflight.txt.exit" 1 "H preflight"
assert_exit "$OUTPUT/H-run-migration.txt.exit" 1 "H run-migration"
assert_grep "$OUTPUT/H-preflight.txt" '\[FAIL\] wal2json numbers.*timed out.*WAL2JSON_NUMERIC_AS_STRING=no, but 1 column.*billing\.orders\.id' "H FAIL names the column"
[ ! -f "$OUTPUT/H-run-migration.txt.args" ] || { echo "ASSERT FAIL H: copy started" >&2; exit 1; }

assert_exit "$OUTPUT/I-preflight.txt.exit" 0 "I preflight"
assert_exit "$OUTPUT/I-run-migration.txt.exit" 0 "I run-migration"
assert_grep "$OUTPUT/I-preflight.txt" '\[WARN\] wal2json numbers.*timed out.*WAL2JSON_NUMERIC_AS_STRING=no and no in-scope' "I WARN"
assert_no_grep "$OUTPUT/I-run-migration.txt.args" 'wal2json-numeric-as-string' "I no flag"

assert_exit "$OUTPUT/J-preflight.txt.exit" 1 "J preflight"
assert_exit "$OUTPUT/J-run-migration.txt.exit" 1 "J run-migration"
assert_grep "$OUTPUT/J-run-migration.txt" 'WAL2JSON_NUMERIC_AS_STRING=no, but the column scan failed' "J scan error FAIL"
[ ! -f "$OUTPUT/J-run-migration.txt.args" ] || { echo "ASSERT FAIL J: copy started" >&2; exit 1; }

echo "== done. outputs in $OUTPUT =="
cat "$OUTPUT/summary.txt"
