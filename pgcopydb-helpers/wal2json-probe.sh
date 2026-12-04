#!/bin/bash
#
# wal2json-probe.sh — checks that the source's wal2json accepts the
# numeric-data-types-as-string option that --wal2json-numeric-as-string asks for,
# and whether in-scope int8/numeric values exceed 2^53.
#
# Sourced by preflight-check.sh (wal2json numbers) and run-migration.sh (fail
# fast before the copy). Not run directly.
#
# wal2json_probe URI prints one line "STATUS|KIND|detail" and always returns 0.
#   PASS|ok           wal2json accepts the option (2.6 or later)
#   FAIL|old_version  wal2json rejects the option (older than 2.6): pgcopydb would copy
#   FAIL|not_installed   everything, then stop at the first START_REPLICATION
#   FAIL|not_allowed
#   FAIL|bad_timeout  WAL2JSON_PROBE_TIMEOUT is not a whole number of seconds (no SQL is run)
#   WARN|timeout      the probe could not run, so nothing is known either way;
#   WARN|slots_full   run-migration.sh stops on these two unless WAL2JSON_PROBE_SKIP=1
#   WARN|no_privilege
#   WARN|error
#
# How: create a TEMPORARY logical slot (dropped when the session ends, even on
# error), peek one change with the option, drop the slot. wal2json has no
# version function, so an old one is reported as "older than 2.6".
# Slot creation waits for open transactions, so it runs under
# WAL2JSON_PROBE_TIMEOUT: whole seconds (default 60; a trailing "s" is accepted, so 60s
# still works; 0 turns the timeout off and the probe waits as long as it takes).
# A timeout is a WARN naming the oldest open transaction.
#
# wal2json_large_numbers URI [schema_clause] [table_clause] prints
# "COUNT|schema.table.col|max" (0|| when none) or "ERROR|detail". Always returns 0.
# schema_clause / table_clause are filters-lib.sh fragments (schema_clause n.nspname,
# table_clause n.nspname c.relname). Read-only: exact min()/max() on columns that
# lead a btree index (including on partitions), pg_stats for the rest. Unindexed
# never-analyzed columns are skipped; an un-ANALYZEd PK is still caught.

WAL2JSON_PROBE_SLOT_PREFIX="pgcopydb_w2j_probe_"

_w2j_q() { psql "$1" -X -A -t -q -v ON_ERROR_STOP=1 -c "$2" 2>&1; }

_w2j_oldest_xact() {
    _w2j_q "$1" "SELECT format('pid %s, transaction open for %s, state %s', pid, date_trunc('second', now() - xact_start), coalesce(state, 'unknown')) FROM pg_stat_activity WHERE xact_start IS NOT NULL AND pid <> pg_backend_pid() AND (backend_xid IS NOT NULL OR backend_xmin IS NOT NULL) ORDER BY xact_start LIMIT 1" | head -n1
}

# First line is the FAIL detail; the rest is the shared fix text.
wal2json_old_with_big_text() {
    local qual="$1" val="$2"
    printf '%s max %s > 2^53 and source wal2json < 2.6 — CDC will round these values.\n' "$qual" "$val"
    printf '         Fix: upgrade your Postgres to a version shipping wal2json 2.6 or newer (e.g. Aurora, Supabase, Crunchy Data, self-managed).\n'
    printf '              run-migration.sh then adds --wal2json-numeric-as-string automatically.\n'
    printf '         Alternative if you can'\''t upgrade: set OUTPUT_PLUGIN=pgoutput in ~/.env\n'
    printf '         To accept rounding anyway: WAL2JSON_PROBE_SKIP=1 (logged)\n'
}

wal2json_probe() {
    local uri="$1" raw="${WAL2JSON_PROBE_TIMEOUT:-60}" secs timeout slot pre priv free max out rc left oldest err
    # Temporary slots are writes. preflight-check.sh exports default_transaction_read_only=on
    # via PGOPTIONS; override for this function so the peek can run.
    local -x PGOPTIONS="-c default_transaction_read_only=off"
    # statement_timeout reads a bare number as milliseconds. Take whole seconds, check them
    # here, before any SQL, and pass Postgres only a number we built ("<n>s", or 0 for off).
    if [[ "$raw" =~ ^([0-9]+)s?$ ]] && [ "${#BASH_REMATCH[1]}" -le 7 ] && [ "$((10#${BASH_REMATCH[1]}))" -le 2147483 ]; then
        secs=$((10#${BASH_REMATCH[1]}))
    else
        echo "FAIL|bad_timeout|WAL2JSON_PROBE_TIMEOUT='$raw' is not valid: use whole seconds from 0 to 2147483 (for example 60; 0 turns the timeout off). The probe was not run"; return 0
    fi
    if [ "$secs" -eq 0 ]; then timeout=0; else timeout="${secs}s"; fi
    slot="${WAL2JSON_PROBE_SLOT_PREFIX}$$_$(date +%s)"

    # 1. Can we make a slot at all? REPLICATION (or rds_replication on RDS/Aurora) and a free slot.
    pre=$(_w2j_q "$uri" "SELECT (r.rolreplication OR r.rolsuper OR CASE WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'rds_replication') THEN pg_has_role(current_user, 'rds_replication', 'member') ELSE false END)::text || '|' || (current_setting('max_replication_slots')::int - (SELECT count(*) FROM pg_replication_slots))::text || '|' || current_setting('max_replication_slots') FROM pg_roles r WHERE r.rolname = current_user")
    if [[ "$pre" != *"|"*"|"* ]]; then
        echo "WARN|error|could not check replication privileges on the source: $(echo "$pre" | head -n1)"; return 0
    fi
    IFS='|' read -r priv free max <<< "$pre"
    if [ "$priv" != "true" ]; then
        echo "WARN|no_privilege|$(_w2j_q "$uri" "SELECT current_user") has no REPLICATION (or rds_replication), so wal2json support could not be probed. pgcopydb needs it too; grant it, or rerun as a replication role"; return 0
    fi
    if [ "${free:-0}" -le 0 ]; then
        echo "WARN|slots_full|max_replication_slots is full ($max of $max in use), so wal2json support could not be probed. pgcopydb needs a free slot too; drop an unused slot or raise max_replication_slots"; return 0
    fi

    # 2. Probe in one session: the temporary slot goes away when psql exits, error or not.
    # Slot creation waits on a lock per open transaction, so lock_timeout (preflight-check.sh sets
    # 5s in PGOPTIONS) would cut it short; only WAL2JSON_PROBE_TIMEOUT bounds the wait here.
    out=$(psql "$uri" -X -A -t -q -v ON_ERROR_STOP=1 -v slot="$slot" 2>&1 <<SQL
SET statement_timeout = '$timeout';
SET lock_timeout = 0;
SELECT 1 FROM pg_create_logical_replication_slot(:'slot', 'wal2json', true);
SELECT count(*) FROM pg_logical_slot_peek_changes(:'slot', NULL, 1, 'numeric-data-types-as-string', 'true');
SELECT pg_drop_replication_slot(:'slot');
SQL
)
    rc=$?
    err=$(echo "$out" | grep -m1 -E 'ERROR|FATAL|error' | sed -E 's/^.*(ERROR|FATAL): +//')

    # 3. Never leave a slot behind.
    left=$(_w2j_q "$uri" "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot'")
    if [ "$left" != "0" ]; then
        _w2j_q "$uri" "SELECT pg_drop_replication_slot('$slot')" >/dev/null
        left=$(_w2j_q "$uri" "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot'")
        [ "$left" != "0" ] && err="$err (probe slot $slot was left behind; drop it by hand)"
    fi

    if [ "$rc" -eq 0 ]; then
        echo "PASS|ok|wal2json accepts numeric-data-types-as-string (wal2json 2.6 or later)"
    elif [[ "$out" == *"numeric-data-types-as-string"*"is unknown"* ]]; then
        echo "FAIL|old_version|the source's wal2json is older than 2.6 (it rejects numeric-data-types-as-string; wal2json reports no version to SQL). pgcopydb would copy everything, then stop at the first START_REPLICATION. Upgrade wal2json to 2.6+ (on a managed service: an engine version that ships 2.6+), or use OUTPUT_PLUGIN=pgoutput"
    elif [[ "$out" == *"could not access file"* ]]; then
        echo "FAIL|not_installed|wal2json is not installed on the source ($err). Install wal2json 2.6+, or use OUTPUT_PLUGIN=pgoutput"
    elif [[ "$out" == *"may not be used as an output plugin"* ]]; then
        echo "FAIL|not_allowed|the source does not allow wal2json as an output plugin ($err). Add it to output_plugin_libraries, or use OUTPUT_PLUGIN=pgoutput"
    elif [[ "$out" == *"statement timeout"* ]]; then
        oldest=$(_w2j_oldest_xact "$uri")
        echo "WARN|timeout|creating the probe slot timed out after ${secs}s (WAL2JSON_PROBE_TIMEOUT): slot creation waits for open transactions to finish. Oldest open transaction: ${oldest:-none found}. pgcopydb will wait for it the same way. Set WAL2JSON_PROBE_TIMEOUT to wait longer, or end that transaction"
    elif [[ "$out" == *"replication slots are in use"* ]]; then
        echo "WARN|slots_full|all replication slots are in use, so wal2json support could not be probed. pgcopydb needs a free slot too; drop an unused slot or raise max_replication_slots"
    elif [[ "$out" == *"permission denied"* || "$out" == *"must be superuser or replication role"* || "$out" == *"REPLICATION attribute"* ]]; then
        echo "WARN|no_privilege|no permission to create a replication slot ($err), so wal2json support could not be probed"
    else
        echo "WARN|error|could not probe wal2json: ${err:-$(echo "$out" | head -n1)}"
    fi
    return 0
}

# In-scope int8 / bigint / numeric (and domains over them) with abs(value) > 2^53.
# $2 / $3 are optional SQL fragments from filters-lib.sh (schema_clause / table_clause).
wal2json_large_numbers() {
    local uri="$1" schema_where="${2:-}" table_filter="${3:-}" out rc err line
    out=$(psql "$uri" -X -A -t -q -v ON_ERROR_STOP=1 2>&1 <<SQL
SET statement_timeout = '30s';
SET lock_timeout = '5s';
SET default_transaction_read_only = on;
WITH RECURSIVE numericish AS (
    SELECT oid FROM pg_type WHERE oid IN ('int8'::regtype, 'numeric'::regtype)
    UNION
    SELECT t.oid FROM pg_type t JOIN numericish n ON t.typbasetype = n.oid WHERE t.typtype = 'd'
),
cols AS (
    SELECT n.nspname, c.relname, a.attname, a.attnum, c.oid AS relid
    FROM pg_attribute a
    JOIN pg_class c ON c.oid = a.attrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE a.attnum > 0 AND NOT a.attisdropped
      AND c.relkind IN ('r', 'p')
      AND a.atttypid IN (SELECT oid FROM numericish)
      AND n.nspname NOT LIKE 'pg_%' AND n.nspname <> 'information_schema'
      ${schema_where}${table_filter}
),
indexed_cols AS (
    SELECT cols.*
    FROM cols
    WHERE EXISTS (
        SELECT 1
        FROM pg_index i
        JOIN pg_class ic ON ic.oid = i.indexrelid
        JOIN pg_am am ON am.oid = ic.relam AND am.amname = 'btree'
        JOIN pg_attribute ia ON ia.attrelid = i.indrelid AND ia.attnum = i.indkey[0]
        WHERE i.indisvalid
          AND i.indpred IS NULL
          AND ia.attname = cols.attname
          AND (i.indrelid = cols.relid
               OR i.indrelid IN (SELECT inhrelid FROM pg_inherits WHERE inhparent = cols.relid))
    )
),
idx_bounds AS (
    SELECT i.nspname, i.relname, i.attname,
           GREATEST(abs(b.mn), abs(b.mx)) AS absmax,
           CASE WHEN abs(b.mx) >= abs(COALESCE(b.mn, b.mx)) THEN b.mx ELSE b.mn END AS extreme
    FROM indexed_cols i
    CROSS JOIN LATERAL (
        SELECT
            (xpath('//min/text()', x))[1]::text::numeric AS mn,
            (xpath('//max/text()', x))[1]::text::numeric AS mx
        FROM query_to_xml(
            format('SELECT min(%I) AS min, max(%I) AS max FROM %I.%I',
                   i.attname, i.attname, i.nspname, i.relname),
            false, false, ''
        ) x
    ) b
    WHERE b.mn IS NOT NULL OR b.mx IS NOT NULL
),
stats_bounds AS (
    SELECT c.nspname, c.relname, c.attname,
           max(abs(v)) AS absmax,
           (ARRAY_AGG(v ORDER BY abs(v) DESC))[1] AS extreme
    FROM cols c
    JOIN pg_stats s ON s.schemaname = c.nspname AND s.tablename = c.relname AND s.attname = c.attname
    LEFT JOIN indexed_cols i ON i.relid = c.relid AND i.attnum = c.attnum
    CROSS JOIN LATERAL unnest(
        COALESCE(s.histogram_bounds::text::numeric[], '{}'::numeric[])
        || COALESCE(s.most_common_vals::text::numeric[], '{}'::numeric[])
    ) v
    WHERE i.relid IS NULL
    GROUP BY 1, 2, 3
),
all_big AS (
    SELECT nspname, relname, attname, absmax, extreme FROM idx_bounds WHERE absmax > 2::numeric ^ 53
    UNION ALL
    SELECT nspname, relname, attname, absmax, extreme FROM stats_bounds WHERE absmax > 2::numeric ^ 53
)
SELECT coalesce((SELECT count(*) FROM all_big), 0)::text
    || '|' || coalesce((SELECT format('%I.%I.%I', nspname, relname, attname) FROM all_big ORDER BY absmax DESC, nspname, relname, attname LIMIT 1), '')
    || '|' || coalesce((SELECT extreme::text FROM all_big ORDER BY absmax DESC, nspname, relname, attname LIMIT 1), '');
SQL
)
    rc=$?
    if [ "$rc" -eq 0 ]; then
        line=$(printf '%s\n' "$out" | tr -d '\r' | sed '/^$/d' | tail -n1)
        if [[ "$line" =~ ^[0-9]+\| ]]; then
            echo "$line"
            return 0
        fi
    fi
    err=$(printf '%s\n' "$out" | grep -m1 -E 'ERROR|FATAL' | sed -E 's/^.*(ERROR|FATAL): +//')
    echo "ERROR|${err:-$(printf '%s\n' "$out" | head -n1)}"
    return 0
}
