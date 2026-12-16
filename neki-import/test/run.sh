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
expect_sql() {  # expect_sql <label> <query that must return t>, as the superuser
  local v
  v=$(PGPASSWORD=pftest psql "host=127.0.0.1 port=$port dbname=appdb user=postgres" -XAtq -c "$2" 2>&1)
  if [ "$v" = "t" ]; then echo "ok   $1: $2"; else echo "FAIL $1: $2 (got $v)"; fails=$((fails + 1)); fi
}
S='([.checks[] | {key: .item, value: .status}] | from_entries)'
RL=router_logins=app_user,pscale_api_router

echo "== A: server defaults (wal_level replica, 10 slots, 100 connections)"
start
pf A1-preview cust_admin -v "$RL,pscale_api_router" -v app_connections=30
expect A1-preview "$S == {\"import login\": \"action\", \"table owners\": \"fix\", \"wal_level\": \"action\", \"replication slots\": \"action\", \"WAL senders\": \"action\", \"connections\": \"action\", \"reverse replication\": \"ok\", \"router login app_user\": \"action\", \"router login pscale_api_router\": \"fix\", \"schema public on the target\": \"info\", \"database and schema access\": \"action\", \"row-level security\": \"ok\", \"max_slot_wal_keep_size\": \"ok\", \"wal_sender_timeout\": \"info\", \"prepared transactions\": \"ok\", \"publications\": \"ok\"}"
expect A1-preview '.fixes == ["GRANT jobs_owner TO pscale_api_import WITH INHERIT TRUE, SET FALSE", "CREATE ROLE pscale_api_router NOLOGIN", "GRANT pscale_api_router TO pscale_api_import WITH INHERIT FALSE, SET TRUE", "GRANT pg_read_all_data, pg_write_all_data TO pscale_api_router"]'
expect A1-preview '.budget == {"slots_max": 10, "slots_need": 34, "slots_neki": 0, "senders_max": 10, "senders_need": 34, "conns_avail": 97, "conns_need": 118, "app_connections": 30}'
expect A1-preview '.ready == false and .attempted == [] and .platform == "PostgreSQL"'
expect A1-preview '.target_sql == ["GRANT CREATE ON SCHEMA public TO app_owner", "GRANT CREATE, USAGE ON SCHEMA public TO worker", "GRANT USAGE ON SCHEMA public TO PUBLIC", "GRANT USAGE ON SCHEMA public TO readonly"]'

# A membership from another grantor, without inheritance: the apply's grant makes a second one, and on 16+ an option
# it leaves out takes its default (SET TRUE), so both must be spelled out.
sql "GRANT jobs_owner TO pscale_api_import WITH INHERIT FALSE, SET FALSE"
pf A2-apply cust_admin -v "$RL" -v app_connections=30 -v apply=on
expect A2-apply "$S | .[\"table owners\"] == \"ok\" and .[\"router login pscale_api_router\"] == \"ok\" and .[\"router login app_user\"] == \"action\" and .[\"import login\"] == \"action\" and .[\"database and schema access\"] == \"action\""
expect A2-apply '(.attempted | length) == 4 and .fixes == [] and .ready == false'
expect_sql A2-apply "SELECT pg_has_role('pscale_api_import', 'jobs_owner', 'USAGE') AND NOT pg_has_role('pscale_api_import', 'jobs_owner', 'SET')"
# The grantor is the role cust_admin inherits ADMIN from, not cust_admin: matching on current_user would miss it.
expect_sql A2-apply "SELECT EXISTS (SELECT 1 FROM pg_auth_members WHERE roleid = 'jobs_owner'::regrole AND member = 'pscale_api_import'::regrole AND grantor = 'dbadmin'::regrole)"

# A non-admin sees other sessions without their backend type; the logical replication launcher then counts as a client.
pf A3-import-login pscale_api_import -v "$RL"
expect A3-import-login '.fixes == [] and .run_as == "pscale_api_import"'
expect A3-import-login '.budget.app_connections <= 1'

sql "CREATE ROLE cloudsqlsuperuser NOLOGIN"
pf A4-cloudsql cust_admin -v "$RL" -v app_connections=30
expect A4-cloudsql '.platform == "Google Cloud SQL" and (.checks[] | select(.item == "wal_level") | .detail | test("cloudsql.logical_decoding"))'
# rds_* roles restored onto plain PostgreSQL: membership in rds_replication gives no replication rights there.
sql "CREATE ROLE rds_replication NOLOGIN; CREATE ROLE rds_superuser NOLOGIN; GRANT rds_replication TO pscale_api_import"
pf A5-rds-roles-only cust_admin -v "$RL" -v app_connections=30
expect A5-rds-roles-only '.platform != "Amazon RDS or Aurora" and (.checks[] | select(.item == "import login") | .status == "action" and (.detail | test("lacks REPLICATION")))'

echo "== B: settings for 17 shards"
start -c wal_level=logical -c max_replication_slots=40 -c max_wal_senders=40 -c max_connections=200 -c max_prepared_transactions=5 -c rds.logical_replication=0
pf B0-default-app postgres -v "$RL"
expect B0-default-app '.budget.app_connections == 0 and .budget.conns_need == 88'
pf B1-apply postgres -v "$RL" -v app_connections=30 -v apply=on
expect B1-apply '.ready == true and .fixes == [] and (.attempted | length) == 7 and any(.attempted[]; . == "GRANT CREATE ON DATABASE appdb TO pscale_api_import")'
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
expect D1-rds-preview 'any(.fixes[]; . == "GRANT rds_replication TO rds_import WITH INHERIT TRUE, SET FALSE") and all(.fixes[]; test("REPLICATION") | not)'
pf D2-rds-apply postgres -v import_login=rds_import -v "$RL" -v app_connections=30 -v apply=on
expect D2-rds-apply "$S | .[\"import login\"] == \"ok\""

echo "== E: the checks from pgcopydb's preflight: slot WAL limit, publications, forced RLS, schema access, prepared transactions"
sql "SELECT pg_drop_replication_slot('neki_leftover_test')"
sql "ALTER SYSTEM SET max_slot_wal_keep_size = '10GB'"
sql "SELECT pg_reload_conf()"
sql "CREATE PUBLICATION everything FOR ALL TABLES"
sql "ALTER TABLE public.users ENABLE ROW LEVEL SECURITY"
sql "ALTER TABLE public.users FORCE ROW LEVEL SECURITY"
# Without pg_read_all_data the import login needs USAGE on each schema: audit is owned by a role it can't reach, so
# it needs a grant; ledger's owner comes with the table owner grant, which gives USAGE as well.
sql "REVOKE pg_read_all_data, pg_write_all_data FROM dbadmin"
sql "CREATE SCHEMA audit; CREATE TABLE audit.log (id int PRIMARY KEY); ALTER TABLE audit.log OWNER TO app_owner"
sql "CREATE ROLE ledger_owner NOLOGIN; GRANT ledger_owner TO dbadmin WITH ADMIN TRUE, INHERIT FALSE, SET FALSE"
sql "CREATE SCHEMA ledger AUTHORIZATION ledger_owner; CREATE TABLE ledger.entries (id int PRIMARY KEY); ALTER TABLE ledger.entries OWNER TO ledger_owner"
sql "GRANT USAGE ON SCHEMA audit, ledger TO app_user; GRANT SELECT, INSERT, UPDATE, DELETE ON audit.log, ledger.entries TO app_user"
sql "BEGIN; SELECT 1; PREPARE TRANSACTION 'pf_test'"
pf E1-preview postgres -v "$RL" -v app_connections=30
expect E1-preview "$S | .[\"max_slot_wal_keep_size\"] == \"warn\" and .[\"publications\"] == \"warn\" and .[\"row-level security\"] == \"fix\" and .[\"database and schema access\"] == \"fix\" and .[\"prepared transactions\"] == \"warn\""
expect E1-preview '.fixes == ["GRANT ledger_owner TO pscale_api_import WITH INHERIT TRUE, SET FALSE", "GRANT USAGE ON SCHEMA audit TO pscale_api_import", "ALTER ROLE pscale_api_import BYPASSRLS"]'
expect E1-preview '.checks[] | select(.item == "database and schema access") | .detail | test("ledger \\(comes with the table owner grant\\)")'
pf E2-apply postgres -v "$RL" -v app_connections=30 -v apply=on
expect E2-apply "$S | .[\"row-level security\"] == \"ok\" and .[\"database and schema access\"] == \"ok\" and .[\"publications\"] == \"warn\""
expect E2-apply '.ready == true'

echo "== F: read-only router roles, schema USAGE for router roles, target_sql grant options, bad arguments"
sql "GRANT pg_read_all_data TO dbadmin WITH ADMIN TRUE"
pf F1-read-router cust_admin -v router_logins=reader_router -v router_privileges=read -v app_connections=30
expect F1-read-router "$S | .[\"router login reader_router\"] == \"fix\""
expect F1-read-router 'any(.fixes[]; . == "GRANT pg_read_all_data TO reader_router") and all(.fixes[]; test("pg_write_all_data") | not)'
sql "CREATE ROLE jobs_less LOGIN; GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public, jobs, audit, ledger TO jobs_less; GRANT USAGE, SELECT, UPDATE ON ALL SEQUENCES IN SCHEMA public, jobs TO jobs_less; GRANT USAGE ON SCHEMA audit, ledger TO jobs_less; GRANT jobs_less TO pscale_api_import WITH INHERIT FALSE, SET TRUE"
pf F2-router-usage postgres -v router_logins=jobs_less -v app_connections=30
expect F2-router-usage '.checks[] | select(.item == "router login jobs_less") | .status == "action" and (.detail | test("no USAGE on schema jobs"))'
sql "CREATE ROLE mixed NOLOGIN; CREATE ROLE giver NOLOGIN; GRANT USAGE ON SCHEMA public TO giver WITH GRANT OPTION; GRANT USAGE ON SCHEMA public TO mixed; GRANT CREATE ON SCHEMA public TO mixed WITH GRANT OPTION; SET ROLE giver; GRANT USAGE ON SCHEMA public TO mixed"
pf F3-target-sql postgres -v "$RL" -v app_connections=30
expect F3-target-sql 'any(.target_sql[]; . == "GRANT USAGE ON SCHEMA public TO mixed") and any(.target_sql[]; . == "GRANT CREATE ON SCHEMA public TO mixed WITH GRANT OPTION") and any(.target_sql[]; . == "GRANT USAGE ON SCHEMA public TO giver WITH GRANT OPTION")'
expect F3-target-sql 'all(.target_sql[]; test("USAGE, USAGE|CREATE, USAGE ON SCHEMA public TO mixed") | not)'
PGPASSWORD=pftest psql "host=127.0.0.1 port=$port dbname=appdb user=postgres" -X -f "$preflight" \
  -v import_login=pscale_api_import -v target_shards=17 -v apply=dryrun >"$out/F4-bad-apply.out" 2>&1
if grep -q 'apply is on or off' "$out/F4-bad-apply.out" && ! grep -q '^NEKI_SOURCE_PREFLIGHT_JSON' "$out/F4-bad-apply.out"; then
  echo "ok   F4-bad-apply: apply=dryrun refused before any check"
else echo "FAIL F4-bad-apply: apply=dryrun not refused"; fails=$((fails + 1)); fi
pf F5-schema-typo postgres -v "$RL" -v app_connections=30 -v schemas=public,pubilc
expect F5-schema-typo '(.checks[] | select(.item == "schemas") | .status == "action" and (.detail | test("pubilc"))) and .ready == false'

echo "== G: a role that owns tables and is also a router login; an option held already is kept"
# G relies on earlier passes on this server: the import login has REPLICATION from B1. Since D created rds_replication
# and B's server has rds.logical_replication, the server counts as RDS, so without that attribute the import login
# check would add a GRANT rds_replication to G1's attempted list.
sql "CREATE ROLE shop_app LOGIN; CREATE SCHEMA shop AUTHORIZATION shop_app; CREATE TABLE shop.items (id int PRIMARY KEY); ALTER TABLE shop.items OWNER TO shop_app"
pf G1-owner-router postgres -v router_logins=shop_app -v schemas=shop -v app_connections=30 -v apply=on
expect G1-owner-router '.ready == true and .attempted == ["GRANT shop_app TO pscale_api_import WITH INHERIT TRUE, SET TRUE"]'
expect_sql G1-owner-router "SELECT pg_has_role('pscale_api_import', 'shop_app', 'USAGE') AND pg_has_role('pscale_api_import', 'shop_app', 'SET')"
pf G2-owner-router-again postgres -v router_logins=shop_app -v schemas=shop -v app_connections=30 -v apply=on
expect G2-owner-router-again '.attempted == [] and .ready == true'
sql "CREATE ROLE kept_owner NOLOGIN; CREATE SCHEMA kept AUTHORIZATION kept_owner; CREATE TABLE kept.t (id int PRIMARY KEY); ALTER TABLE kept.t OWNER TO kept_owner; GRANT kept_owner TO pscale_api_import WITH INHERIT FALSE, SET TRUE"
sql "ALTER SYSTEM SET wal_sender_timeout = 0"
sql "SELECT pg_reload_conf()"
pf G3-keep-set postgres -v schemas=kept -v app_connections=30 -v apply=on
expect G3-keep-set '.checks[] | select(.item == "wal_sender_timeout") | .detail == "0 (disabled)"'
expect_sql G3-keep-set "SELECT pg_has_role('pscale_api_import', 'kept_owner', 'USAGE') AND pg_has_role('pscale_api_import', 'kept_owner', 'SET')"

echo
if [ $fails -eq 0 ]; then echo "all assertions passed ($image)"; else echo "$fails failed ($image)"; for f in "$out"/*.out; do echo "----- $(basename "$f")"; grep -E '^  \[|ERROR|^psql' "$f"; done; fi
exit $((fails > 0))
