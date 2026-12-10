#!/bin/bash
#
# wal2json-probe.sh: decides whether a wal2json run gets --wal2json-numeric-as-string.
# Sourced by preflight-check.sh (check 18) and run-migration.sh. Not run directly.
# Background and the full decision table: README.md "Output plugin".

WAL2JSON_PROBE_SLOT_PREFIX="pgcopydb_w2j_probe_"

_w2j_q() { psql "$1" -X -A -t -q -v ON_ERROR_STOP=1 -c "$2" 2>&1; }

_w2j_oldest_xact() {
    _w2j_q "$1" "SELECT format('pid %s, transaction open for %s, state %s', pid, date_trunc('second', now() - xact_start), coalesce(state, 'unknown')) FROM pg_stat_activity WHERE xact_start IS NOT NULL AND pid <> pg_backend_pid() AND (backend_xid IS NOT NULL OR backend_xmin IS NOT NULL) ORDER BY xact_start LIMIT 1" | head -n1
}

# wal2json_numbers_check URI [schema_clause] [table_clause] prints "LEVEL|ACTION|message",
# then optional fix lines. LEVEL is PASS, WARN or FAIL. ACTION is flag (add
# --wal2json-numeric-as-string), noflag (run without it) or stop (do not start).
# WAL2JSON_NUMERIC_AS_STRING=yes|no is the operator's answer when the probe has none.
wal2json_numbers_check() {
    local uri="$1" schema_where="${2:-}" table_filter="${3:-}" ov="${WAL2JSON_NUMERIC_AS_STRING:-}"
    local w2j kind detail big count rest qual reason
    case "$ov" in
        ""|yes|no) ;;
        *) echo "FAIL|stop|WAL2JSON_NUMERIC_AS_STRING='$ov' is not valid: use yes, no, or leave it unset"; return 0 ;;
    esac
    w2j=$(wal2json_probe "$uri")
    kind=${w2j#*|}; kind=${kind%%|*}
    detail=${w2j#*|}; detail=${detail#*|}
    case "${w2j%%|*}|$kind" in
        PASS\|*)
            echo "PASS|flag|wal2json 2.6+, so run-migration.sh adds --wal2json-numeric-as-string and numbers stay exact" ;;
        FAIL\|old_version)
            if [ "$ov" = "yes" ]; then
                echo "FAIL|stop|WAL2JSON_NUMERIC_AS_STRING=yes, but $detail"; return 0
            fi
            big=$(wal2json_large_numbers "$uri" "$schema_where" "$table_filter")
            if [[ "$big" == ERROR* ]]; then
                if [ "$ov" = "no" ]; then
                    echo "WARN|noflag|source wal2json < 2.6 and the column scan failed (${big#ERROR|}). WAL2JSON_NUMERIC_AS_STRING=no, so the run starts without the flag and accepts any rounding"
                else
                    echo "FAIL|stop|source wal2json < 2.6 and could not scan in-scope bigint/numeric columns (${big#ERROR|})"
                    echo "         To start anyway and accept any rounding: WAL2JSON_NUMERIC_AS_STRING=no (logged)"
                fi
                return 0
            fi
            count=${big%%|*}; rest=${big#*|}; qual=${rest%%|*}; reason=${rest#*|}
            if [ "${count:-0}" -eq 0 ]; then
                echo "WARN|noflag|source wal2json < 2.6. No in-scope bigint/numeric value above 2^53 seen and no numeric wider than 15 digits. Unindexed columns are only seen after ANALYZE, so run ANALYZE on the source if it has not run. Upgrade wal2json before values grow past 2^53"
            elif [ "$ov" = "no" ]; then
                echo "WARN|noflag|source wal2json < 2.6 and $count column(s) CDC will round (e.g. $qual $reason). WAL2JSON_NUMERIC_AS_STRING=no, so the run starts without the flag and accepts the rounding"
            else
                echo "FAIL|stop|$count column(s) CDC will round on wal2json < 2.6 (e.g. $qual $reason)"
                echo "         Fix: upgrade the source to an engine version that ships wal2json 2.6+; run-migration.sh then adds --wal2json-numeric-as-string."
                echo "         Or set OUTPUT_PLUGIN=pgoutput in ~/.env. To accept the rounding: WAL2JSON_NUMERIC_AS_STRING=no (logged)"
            fi ;;
        FAIL\|*)
            echo "FAIL|stop|$detail" ;;
        *)
            # timeout, full slots, no privilege, any other error: the version is unknown, so fail closed.
            case "$ov" in
                yes) echo "WARN|flag|$detail. WAL2JSON_NUMERIC_AS_STRING=yes, so the flag is added. If the source's wal2json is older than 2.6, CDC stops at the first START_REPLICATION after the copy" ;;
                no)
                    # Version unknown: only run without the flag if nothing in scope would round.
                    big=$(wal2json_large_numbers "$uri" "$schema_where" "$table_filter")
                    if [[ "$big" == ERROR* ]]; then
                        echo "FAIL|stop|$detail. WAL2JSON_NUMERIC_AS_STRING=no, but the column scan failed (${big#ERROR|}), so rounding can't be ruled out"
                        echo "         Fix the cause and rerun, or set WAL2JSON_NUMERIC_AS_STRING=yes if the source's wal2json is 2.6+"
                        return 0
                    fi
                    count=${big%%|*}; rest=${big#*|}; qual=${rest%%|*}; reason=${rest#*|}
                    if [ "${count:-0}" -eq 0 ]; then
                        echo "WARN|noflag|$detail. WAL2JSON_NUMERIC_AS_STRING=no and no in-scope bigint/numeric value above 2^53 or numeric wider than 15 digits was seen, so the run starts without the flag"
                    else
                        echo "FAIL|stop|$detail. WAL2JSON_NUMERIC_AS_STRING=no, but $count column(s) CDC would round without the flag (e.g. $qual $reason)"
                        echo "         Set WAL2JSON_NUMERIC_AS_STRING=yes if the source's wal2json is 2.6+, or fix the probe cause and rerun"
                    fi ;;
                *)   echo "FAIL|stop|$detail"
                     echo "         Fix the cause and rerun. If you know the source's wal2json version, set WAL2JSON_NUMERIC_AS_STRING=yes (2.6+) or no (older; runs only if no in-scope column would round)" ;;
            esac ;;
    esac
    return 0
}

# wal2json_probe URI prints "STATUS|KIND|detail": PASS|ok (2.6+), FAIL|old_version,
# FAIL|not_installed, FAIL|not_allowed, FAIL|bad_timeout, or WARN|<kind> when it could not tell.
# It peeks one change through a temporary slot because wal2json reports no version to SQL.
wal2json_probe() {
    local uri="$1" raw="${WAL2JSON_PROBE_TIMEOUT:-60}" secs timeout slot pre priv free max out rc left oldest err
    # Temporary slots are writes; preflight-check.sh exports default_transaction_read_only=on.
    local -x PGOPTIONS="-c default_transaction_read_only=off"
    # statement_timeout reads a bare number as milliseconds, so only pass "<n>s" or 0.
    if [[ "$raw" =~ ^([0-9]+)s?$ ]] && [ "${#BASH_REMATCH[1]}" -le 7 ] && [ "$((10#${BASH_REMATCH[1]}))" -le 2147483 ]; then
        secs=$((10#${BASH_REMATCH[1]}))
    else
        echo "FAIL|bad_timeout|WAL2JSON_PROBE_TIMEOUT='$raw' is not valid: use whole seconds from 0 to 2147483 (for example 60; 0 turns the timeout off). The probe was not run"; return 0
    fi
    if [ "$secs" -eq 0 ]; then timeout=0; else timeout="${secs}s"; fi
    slot="${WAL2JSON_PROBE_SLOT_PREFIX}$$_$(date +%s)"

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

    # Slot creation waits on each open transaction's lock, so preflight's 5s lock_timeout is lifted.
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
        if [ "$(_w2j_q "$uri" "SELECT pg_is_in_recovery()")" = "t" ]; then
            echo "WARN|timeout|creating the probe slot timed out after ${secs}s (WAL2JSON_PROBE_TIMEOUT). The source is a standby: slot creation waits for the primary to log a running-transactions snapshot, and the primary's open transactions are not visible here. Run SELECT pg_log_standby_snapshot(); on the primary, or wait for its open transactions to end. pgcopydb will wait the same way"
        else
            oldest=$(_w2j_oldest_xact "$uri")
            [ -n "$oldest" ] || oldest="none visible to $(_w2j_q "$uri" "SELECT current_user") (without pg_read_all_stats, sessions of other roles are hidden)"
            echo "WARN|timeout|creating the probe slot timed out after ${secs}s (WAL2JSON_PROBE_TIMEOUT): slot creation waits for open transactions to finish. Oldest open transaction: $oldest. pgcopydb will wait for it the same way. Set WAL2JSON_PROBE_TIMEOUT to wait longer, or end that transaction"
        fi
    elif [[ "$out" == *"replication slots are in use"* ]]; then
        echo "WARN|slots_full|all replication slots are in use, so wal2json support could not be probed. pgcopydb needs a free slot too; drop an unused slot or raise max_replication_slots"
    elif [[ "$out" == *"permission denied"* || "$out" == *"must be superuser or replication role"* || "$out" == *"REPLICATION attribute"* ]]; then
        echo "WARN|no_privilege|no permission to create a replication slot ($err), so wal2json support could not be probed"
    else
        echo "WARN|error|could not probe wal2json: ${err:-$(echo "$out" | head -n1)}"
    fi
    return 0
}

# wal2json_large_numbers URI [schema_clause] [table_clause] prints "COUNT|schema.table.col|reason"
# ("0||" when none) or "ERROR|detail". It lists the in-scope columns that CDC rounds through a
# double: int8/numeric values above 2^53, and numeric columns with no precision limit or more
# than 15 digits with a fractional scale. Read-only. The clauses are filters-lib.sh fragments.
# shortcut: values in unindexed, never-analyzed columns are not seen; add a scan if that bites.
wal2json_large_numbers() {
    local uri="$1" schema_where="${2:-}" table_filter="${3:-}" out rc err line
    out=$(psql "$uri" -X -A -t -q -v ON_ERROR_STOP=1 2>&1 <<SQL
SET statement_timeout = '30s';
SET lock_timeout = '5s';
SET default_transaction_read_only = on;
WITH RECURSIVE numericish AS (
    SELECT oid, oid = 'numeric'::regtype AS isnum FROM pg_type WHERE oid IN ('int8'::regtype, 'numeric'::regtype)
    UNION
    SELECT t.oid, n.isnum FROM pg_type t JOIN numericish n ON t.typbasetype = n.oid WHERE t.typtype = 'd'
),
cols AS (
    SELECT n.nspname, c.relname, a.attname, a.attnum, c.oid AS relid, c.relispartition, nt.isnum,
           CASE WHEN a.atttypmod <> -1 THEN a.atttypmod ELSE t.typtypmod END AS typmod
    FROM pg_attribute a
    JOIN pg_class c ON c.oid = a.attrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    JOIN numericish nt ON nt.oid = a.atttypid
    JOIN pg_type t ON t.oid = a.atttypid
    WHERE a.attnum > 0 AND NOT a.attisdropped
      AND c.relkind IN ('r', 'p')
      AND n.nspname NOT LIKE 'pg_%' AND n.nspname <> 'information_schema'
      ${schema_where}${table_filter}
),
wide_numeric AS (
    SELECT nspname, relname, attname,
           CASE WHEN typmod = -1 THEN 'is numeric with no precision limit'
                ELSE format('is numeric(%s,%s), wider than 15 digits', prec, scale) END AS reason
    FROM (SELECT *, ((typmod - 4) >> 16) & 65535 AS prec, (((typmod - 4) & 2047) # 1024) - 1024 AS scale
          FROM cols WHERE isnum AND NOT relispartition) w
    WHERE typmod = -1 OR (prec > 15 AND scale > 0)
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
risky AS (
    SELECT nspname, relname, attname, absmax, format('max %s > 2^53', extreme) AS reason FROM idx_bounds WHERE absmax > 2::numeric ^ 53
    UNION ALL
    SELECT nspname, relname, attname, absmax, format('max %s > 2^53', extreme) FROM stats_bounds WHERE absmax > 2::numeric ^ 53
    UNION ALL
    SELECT nspname, relname, attname, NULL, reason FROM wide_numeric
),
example AS (
    SELECT format('%I.%I.%I', nspname, relname, attname) AS qual, reason
    FROM risky ORDER BY absmax DESC NULLS LAST, nspname, relname, attname LIMIT 1
)
SELECT (SELECT count(DISTINCT (nspname, relname, attname)) FROM risky)::text
    || '|' || coalesce((SELECT qual FROM example), '')
    || '|' || coalesce((SELECT reason FROM example), '');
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
