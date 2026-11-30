#!/usr/bin/env bash
# Runs source-preflight.sql against throwaway PostgreSQL containers loaded with fixture.sql, and asserts on each
# pass's NEKI_SOURCE_PREFLIGHT_JSON line. Exits non-zero on any failed assertion, a missing JSON line, or a psql error.
#   test/run.sh [image]      (default postgres:17; uses an image already pulled, never pulls)
#   PREFLIGHT=<other.sql> test/run.sh   to run a modified copy (mutation testing)
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
image=${1:-postgres:17}
preflight=${PREFLIGHT:-$here/source-preflight.sql}
port=55432
name=neki-preflight-test
out=$(mktemp -d)
fails=0

docker image inspect "$image" >/dev/null 2>&1 || { echo "image $image not present locally; pull it yourself first" >&2; exit 2; }
trap 'docker rm -f "$name" >/dev/null 2>&1 || true; rm -rf "$out"' EXIT

start() {
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --rm --name "$name" -e POSTGRES_PASSWORD=pftest -p "127.0.0.1:$port:5432" "$image" "$@" >/dev/null || exit 2
  for _ in $(seq 1 120); do
    PGPASSWORD=pftest psql -h 127.0.0.1 -p "$port" -U postgres -XAtqc 'select 1' >/dev/null 2>&1 && break
    perl -e 'select(undef, undef, undef, 0.5)'
  done
  PGPASSWORD=pftest psql -h 127.0.0.1 -p "$port" -U postgres -X -q -v ON_ERROR_STOP=1 -f "$here/test/fixture.sql" >/dev/null || exit 2
}
sql() { PGPASSWORD=pftest psql "host=127.0.0.1 port=$port dbname=appdb user=postgres" -XAtq -v ON_ERROR_STOP=1 -c "$1" >/dev/null || exit 2; }
pf() {  # pf <pass> <user> [psql -v args...]
  local pass=$1 user=$2; shift 2
  PGPASSWORD=pftest psql "host=127.0.0.1 port=$port dbname=appdb user=$user" -X -f "$preflight" \
    -v import_login=pscale_api_import -v target_shards=17 "$@" >"$out/$pass.out" 2>&1
  local rc=$?
  [ $rc -eq 0 ] || { echo "FAIL $pass: psql exited $rc"; fails=$((fails + 1)); }
  grep -q '^NEKI_SOURCE_PREFLIGHT_JSON ' "$out/$pass.out" || { echo "FAIL $pass: no JSON line"; fails=$((fails + 1)); }
}
expect() {  # expect <pass> <jq filter that must be true>
  local j
  j=$(grep '^NEKI_SOURCE_PREFLIGHT_JSON ' "$out/$1.out" | tail -1 | sed 's/^NEKI_SOURCE_PREFLIGHT_JSON //')
  if [ -n "$j" ] && jq -e "$2" >/dev/null 2>&1 <<<"$j"; then echo "ok   $1: $2"
  else echo "FAIL $1: $2"; fails=$((fails + 1)); fi
}
S='([.checks[] | {key: .item, value: .status}] | from_entries)'
RL=router_logins=app_user,pscale_api_router

echo "== A: server defaults (wal_level replica, 10 slots, 100 connections)"
start
pf A1-preview cust_admin -v "$RL,pscale_api_router" -v app_connections=30
expect A1-preview "$S == {\"import login\": \"action\", \"table owners\": \"fix\", \"wal_level\": \"action\", \"replication slots\": \"action\", \"WAL senders\": \"action\", \"connections\": \"action\", \"reverse replication\": \"ok\", \"router login app_user\": \"action\", \"router login pscale_api_router\": \"fix\", \"schema public on the target\": \"info\"}"
expect A1-preview '.fixes == ["GRANT jobs_owner TO pscale_api_import WITH INHERIT TRUE, SET FALSE", "CREATE ROLE pscale_api_router NOLOGIN", "GRANT pscale_api_router TO pscale_api_import WITH INHERIT FALSE, SET TRUE", "GRANT pg_read_all_data, pg_write_all_data TO pscale_api_router"]'
expect A1-preview '.budget == {"slots_max": 10, "slots_need": 34, "slots_neki": 0, "senders_max": 10, "senders_need": 34, "conns_avail": 97, "conns_need": 118, "app_connections": 30}'
expect A1-preview '.ready == false and .attempted == []'
expect A1-preview '.target_sql == ["GRANT CREATE ON SCHEMA public TO app_owner", "GRANT CREATE, USAGE ON SCHEMA public TO worker", "GRANT USAGE ON SCHEMA public TO PUBLIC", "GRANT USAGE ON SCHEMA public TO readonly"]'

pf A2-apply cust_admin -v "$RL" -v app_connections=30 -v apply=on
expect A2-apply "$S | .[\"table owners\"] == \"ok\" and .[\"router login pscale_api_router\"] == \"ok\" and .[\"router login app_user\"] == \"action\" and .[\"import login\"] == \"action\""
expect A2-apply '(.attempted | length) == 4 and .fixes == [] and .ready == false'

# A non-admin sees other sessions without their backend type; the logical replication launcher then counts as a client.
pf A3-import-login pscale_api_import -v "$RL"
expect A3-import-login '.fixes == [] and .run_as == "pscale_api_import"'
expect A3-import-login '.budget.app_connections <= 1'

echo "== B: settings for 17 shards"
start -c wal_level=logical -c max_replication_slots=40 -c max_wal_senders=40 -c max_connections=200
pf B0-default-app postgres -v "$RL"
expect B0-default-app '.budget.app_connections == 0 and .budget.conns_need == 88'
pf B1-apply postgres -v "$RL" -v app_connections=30 -v apply=on
expect B1-apply '.ready == true and .fixes == [] and (.attempted | length) == 6'
expect B1-apply '[.checks[].status] | all(. == "ok" or . == "info")'

echo "== C: a superuser router login, a read-only one, and a leftover Neki slot"
pf C1-router-edge postgres -v router_logins=su_app,reporting -v app_connections=30
expect C1-router-edge "$S | .[\"router login su_app\"] == \"action\" and .[\"router login reporting\"] == \"action\""
expect C1-router-edge '.fixes == ["GRANT reporting TO pscale_api_import WITH INHERIT FALSE, SET TRUE"]'
expect C1-router-edge '.ready == false'
sql "SELECT pg_create_logical_replication_slot('neki_leftover_test', 'pgoutput')"
pf C2-neki-slot postgres -v "$RL" -v app_connections=30
expect C2-neki-slot "$S | .[\"replication slots\"] == \"action\""
expect C2-neki-slot '.budget.slots_need == 35 and .budget.slots_neki == 1'

echo "== D: Amazon RDS-style replication, through membership in rds_replication"
sql "CREATE ROLE rds_replication NOLOGIN; CREATE ROLE rds_import LOGIN PASSWORD 'pftest'"
pf D1-rds-preview postgres -v import_login=rds_import -v "$RL" -v app_connections=30
expect D1-rds-preview "$S | .[\"import login\"] == \"fix\""
expect D1-rds-preview 'any(.fixes[]; . == "GRANT rds_replication TO rds_import") and all(.fixes[]; test("REPLICATION") | not)'
pf D2-rds-apply postgres -v import_login=rds_import -v "$RL" -v app_connections=30 -v apply=on
expect D2-rds-apply "$S | .[\"import login\"] == \"ok\""

echo
if [ $fails -eq 0 ]; then echo "all assertions passed ($image)"; else echo "$fails failed ($image)"; for f in "$out"/*.out; do echo "----- $(basename "$f")"; grep -E '^  \[|ERROR|^psql' "$f"; done; fi
exit $((fails > 0))
