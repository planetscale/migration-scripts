#!/usr/bin/env bash
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/filters-lib.sh" || {
    echo "ERROR: cannot load $SCRIPT_DIR/filters-lib.sh" >&2
    exit 3
}

TOP_PID=$$
trap 'exit 3' TERM
WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/compare-db-size.XXXXXX")
ERRFILE="$WORKDIR/psql.err"
trap 'rm -rf "$WORKDIR"' EXIT

RED='\033[0;31m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

TOP_N=25
STATEMENT_TIMEOUT=300
PGSTATTUPLE_N=0
SAMPLE_TABLES=0
SAMPLE_ROWS=10000
FILTERS_FILE=""

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Compare the on-disk size of the source and target databases and show where the
difference comes from: filter scope, heap, TOAST, indexes, dead tuples, storage
parameters, TOAST compression, large objects, WAL, and files outside relations.

Reads PGCOPYDB_SOURCE_PGURI, PGCOPYDB_TARGET_PGURI and FILTER_FILE from ~/.env.
All sessions are read-only.

Options:
  --top <n>                  Rows per list (default: 25)
  --filters <path>           filters.ini (default: FILTER_FILE from ~/.env, or ~/filters.ini)
  --statement-timeout <s>    Per-query timeout in seconds (default: 300)
  --pgstattuple <n>          Run pgstattuple_approx() on both sides for the n tables with
                             the largest heap difference. Needs the pgstattuple extension
                             and reads the pages that the visibility map does not mark
                             all-visible (default: 0, skip)
  --sample-compression <n>   Sample the TOAST compression method of stored values on both
                             sides for the n tables with the most TOAST on the source
                             (default: 0, skip)
  --sample-rows <n>          Rows per table for --sample-compression (default: 10000)
  -h, --help                 Show this help

Exit codes:
  0  report complete
  1  configuration error
  3  aborted: a required query failed
EOF
    exit "${1:-1}"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --top)                TOP_N="${2:-}"; shift 2 ;;
        --filters)            FILTERS_FILE="${2:-}"; shift 2 ;;
        --statement-timeout)  STATEMENT_TIMEOUT="${2:-}"; shift 2 ;;
        --pgstattuple)        PGSTATTUPLE_N="${2:-}"; shift 2 ;;
        --sample-compression) SAMPLE_TABLES="${2:-}"; shift 2 ;;
        --sample-rows)        SAMPLE_ROWS="${2:-}"; shift 2 ;;
        -h|--help)            usage 0 ;;
        *) echo "Unknown option: $1" >&2; usage 1 ;;
    esac
done

require_int() { [[ "$2" =~ ^[0-9]+$ ]] || { echo "ERROR: $1 requires a non-negative integer, got: '$2'" >&2; exit 1; }; }
require_int --top                "$TOP_N"
require_int --statement-timeout  "$STATEMENT_TIMEOUT"
require_int --pgstattuple        "$PGSTATTUPLE_N"
require_int --sample-compression "$SAMPLE_TABLES"
require_int --sample-rows        "$SAMPLE_ROWS"
(( TOP_N > 0 )) || { echo "ERROR: --top must be greater than 0" >&2; exit 1; }
(( SAMPLE_ROWS > 0 )) || { echo "ERROR: --sample-rows must be greater than 0" >&2; exit 1; }

if [[ ! -f ~/.env ]]; then
    echo "ERROR: ~/.env not found. Create it from the template:" >&2
    echo "  cp ~/env-template ~/.env && chmod 600 ~/.env" >&2
    echo "Then set PGCOPYDB_SOURCE_PGURI and PGCOPYDB_TARGET_PGURI in ~/.env." >&2
    exit 1
fi
set +u
set -a
source ~/.env
set +a
set -u

if [[ -z "${PGCOPYDB_SOURCE_PGURI:-}" || -z "${PGCOPYDB_TARGET_PGURI:-}" ]]; then
    echo "ERROR: PGCOPYDB_SOURCE_PGURI and PGCOPYDB_TARGET_PGURI must be set in ~/.env" >&2
    exit 1
fi

SRC="$PGCOPYDB_SOURCE_PGURI"
TGT="$PGCOPYDB_TARGET_PGURI"
FILTERS_FILE="${FILTERS_FILE:-${FILTER_FILE:-$HOME/filters.ini}}"

export PGOPTIONS="-c default_transaction_read_only=on -c search_path=pg_catalog -c statement_timeout=${STATEMENT_TIMEOUT}s -c lock_timeout=10s"

if [[ -f "$FILTERS_FILE" ]]; then
    parse_filters_ini "$FILTERS_FILE"
    FILTER_DESC="$FILTERS_FILE ($(filter_scope_describe))"
else
    FILTER_DESC="none ($FILTERS_FILE not found, so all objects are in scope)"
fi

log_section() {
    echo ""
    echo -e "${BLUE}${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    printf "${BLUE}${BOLD}  %s${NC}\n" "$1"
    echo -e "${BLUE}${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
}
log_warn() { echo -e "  ${YELLOW}⚠${NC}  $*"; }
log_info() { echo -e "  ${CYAN}ℹ${NC}  $*"; }

redact() { printf '%s' "$1" | sed 's/:\/\/[^:]*:[^@]*@/:\/\/***:***@/'; }

die() {
    {
        echo ""
        printf '  %b✘  FATAL:%b %s\n' "${RED}${BOLD}" "$NC" "$1"
    } >&2
    kill -s TERM "$TOP_PID" 2>/dev/null
    exit 3
}

q() {
    local conn="$1" sql="$2" out rc
    out=$(psql "$conn" -X -v ON_ERROR_STOP=1 -t -A -F $'\t' -c "$sql" 2>"$ERRFILE"); rc=$?
    if (( rc != 0 )); then
        die "query failed on $(redact "$conn").
       psql error:
$(sed 's/^/         /' "$ERRFILE")
       query:
$(printf '%s\n' "$sql" | sed 's/^/         /')"
    fi
    printf '%s\n' "$out" | grep -v '^$' || true
}

q_soft() {
    local out
    out=$(psql "$1" -X -v ON_ERROR_STOP=1 -t -A -F $'\t' -c "$2" 2>"$ERRFILE") || return 1
    printf '%s\n' "$out" | grep -v '^$' || true
}

soft_error() { grep -m1 -E 'ERROR|FATAL|psql:' "$ERRFILE" | sed 's/^psql:[^:]*: //' || true; }

AWK_LIB='
function hb(b,   a, u, i, s) {
    s = (b < 0) ? "-" : ""; a = (b < 0) ? -b : b
    split("B kB MB GB TB PB", u, " "); i = 1
    while (a >= 1024 && i < 6) { a /= 1024; i++ }
    return (i == 1) ? sprintf("%s%d B", s, a) : sprintf("%s%.1f %s", s, a, u[i])
}
function sb(b) { return (b > 0 ? "+" : "") hb(b) }
function ratio(a, b) { return (b > 0) ? sprintf("%.2fx", a / b) : "-" }
function abs(x) { return x < 0 ? -x : x }
function addf(f, s) { return (f == "") ? s : f "; " s }
function ff(o) { if (match(o, /fillfactor=[0-9]+/)) return substr(o, RSTART + 11, RLENGTH - 11); return "100" }
function deadpct(live, dead) { return (live + dead > 0) ? 100 * dead / (live + dead) : 0 }
'

scope_expr() {
    local pred
    pred=$(_oos_relation_pred "$1" "$2" "$3")
    echo "CASE WHEN $1 IN ('pg_catalog','information_schema') OR $1 LIKE 'pg\\_toast%' THEN 'sys' WHEN ${pred:-false} THEN 'out' ELSE 'in' END"
}

USER_SCHEMA_SQL="n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg\\_toast%'"

DB_SQL="SELECT current_database(),
  pg_database_size(current_database()),
  current_setting('server_version'),
  current_setting('server_version_num'),
  current_setting('block_size'),
  coalesce(current_setting('default_toast_compression', true), 'pglz'),
  (SELECT coalesce(sum(coalesce(pg_relation_size(c.oid,'main') + pg_relation_size(c.oid,'fsm') + pg_relation_size(c.oid,'vm') + pg_relation_size(c.oid,'init'), 0)), 0)
     FROM pg_class c WHERE c.relkind IN ('r','i','t','m','S') AND c.relpersistence <> 't' AND NOT c.relisshared),
  (SELECT coalesce(sum(coalesce(pg_relation_size(c.oid,'main') + pg_relation_size(c.oid,'fsm') + pg_relation_size(c.oid,'vm'), 0)), 0)
     FROM pg_class c WHERE c.relkind IN ('r','i','t','m','S') AND c.relpersistence = 't'),
  (SELECT count(*) FROM pg_largeobject_metadata)"

TABLE_SQL="SELECT n.nspname, c.relname, c.relkind, c.relpersistence, $(scope_expr n.nspname c.relname c.oid),
  coalesce(pg_relation_size(c.oid,'main'), 0),
  coalesce(pg_relation_size(c.oid,'fsm') + pg_relation_size(c.oid,'vm') + pg_relation_size(c.oid,'init'), 0),
  CASE WHEN c.reltoastrelid <> 0 THEN coalesce(pg_total_relation_size(c.reltoastrelid), 0) ELSE 0 END,
  coalesce(pg_indexes_size(c.oid), 0),
  c.reltuples::bigint,
  coalesce(s.n_live_tup, 0),
  coalesce(s.n_dead_tup, 0),
  coalesce(to_char(greatest(s.last_vacuum, s.last_autovacuum), 'YYYY-MM-DD'), 'never'),
  coalesce(array_to_string(c.reloptions, ','), '-'),
  (SELECT count(*) FROM pg_index x WHERE x.indrelid = c.oid),
  format('%I.%I', n.nspname, c.relname)
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
LEFT JOIN pg_stat_all_tables s ON s.relid = c.oid
WHERE c.relkind IN ('r','m') AND c.relpersistence <> 't' AND NOT c.relisshared"

INDEX_SQL="SELECT n.nspname, i.relname, t.relname, $(scope_expr n.nspname t.relname t.oid),
  coalesce(pg_relation_size(i.oid), 0),
  x.indisvalid, x.indisprimary, x.indisunique, am.amname,
  coalesce(array_to_string(i.reloptions, ','), '-')
FROM pg_index x
JOIN pg_class i ON i.oid = x.indexrelid
JOIN pg_class t ON t.oid = x.indrelid
JOIN pg_namespace n ON n.oid = t.relnamespace
JOIN pg_am am ON am.oid = i.relam
WHERE t.relkind IN ('r','m') AND t.relpersistence <> 't' AND $USER_SCHEMA_SQL"

column_sql() {
    local comp="'default'"
    (( $1 >= 140000 )) && comp="CASE a.attcompression WHEN 'p' THEN 'pglz' WHEN 'l' THEN 'lz4' ELSE 'default' END"
    echo "SELECT n.nspname, c.relname, a.attname, format_type(a.atttypid, a.atttypmod),
  CASE a.attstorage WHEN 'p' THEN 'plain' WHEN 'e' THEN 'external' WHEN 'm' THEN 'main' ELSE 'extended' END,
  ${comp},
  quote_ident(a.attname), quote_literal(a.attname)
FROM pg_attribute a
JOIN pg_class c ON c.oid = a.attrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r','m') AND c.relpersistence <> 't'
  AND a.attnum > 0 AND NOT a.attisdropped AND a.attlen = -1
  AND $USER_SCHEMA_SQL
  AND ($(scope_expr n.nspname c.relname c.oid)) = 'in'"
}

echo "Reading database totals from SOURCE..." >&2
IFS=$'\t' read -r S_DB S_DBSIZE S_VER S_VERNUM S_BS S_TOASTDEF S_ALLREL S_TEMP S_LO_N <<< "$(q "$SRC" "$DB_SQL")"
echo "Reading database totals from TARGET..." >&2
IFS=$'\t' read -r T_DB T_DBSIZE T_VER T_VERNUM T_BS T_TOASTDEF T_ALLREL T_TEMP T_LO_N <<< "$(q "$TGT" "$DB_SQL")"

echo "Reading table sizes from SOURCE..." >&2
q "$SRC" "$TABLE_SQL" > "$WORKDIR/s_tables.tsv"
echo "Reading table sizes from TARGET..." >&2
q "$TGT" "$TABLE_SQL" > "$WORKDIR/t_tables.tsv"
echo "Reading index sizes from SOURCE..." >&2
q "$SRC" "$INDEX_SQL" > "$WORKDIR/s_indexes.tsv"
echo "Reading index sizes from TARGET..." >&2
q "$TGT" "$INDEX_SQL" > "$WORKDIR/t_indexes.tsv"
echo "Reading column storage settings from SOURCE..." >&2
q "$SRC" "$(column_sql "$S_VERNUM")" > "$WORKDIR/s_columns.tsv"
echo "Reading column storage settings from TARGET..." >&2
q "$TGT" "$(column_sql "$T_VERNUM")" > "$WORKDIR/t_columns.tsv"

NOW=$(date -u '+%Y-%m-%d %H:%M:%S UTC')
echo ""
echo -e "${BOLD}Database Size Comparison — $NOW${NC}"
echo "  SOURCE:  PostgreSQL $S_VER, database $S_DB, block size $S_BS"
echo "  TARGET:  PostgreSQL $T_VER, database $T_DB, block size $T_BS"
echo "  Filters: $FILTER_DESC"
echo "  Delta:   SOURCE minus TARGET. A positive delta means the source is larger."
echo "  Ratio:   SOURCE divided by TARGET."
UNKNOWN_SECTIONS=$(filter_unknown_sections)
[[ -n "$UNKNOWN_SECTIONS" ]] && log_warn "filters.ini sections not used for scope: $UNKNOWN_SECTIONS"

log_section "1. Size by category (database $S_DB / $T_DB)"
awk -F'\t' -v sdb="$S_DBSIZE" -v tdb="$T_DBSIZE" -v sall="$S_ALLREL" -v tall="$T_ALLREL" \
    -v stemp="$S_TEMP" -v ttemp="$T_TEMP" -v slo="$S_LO_N" -v tlo="$T_LO_N" "$AWK_LIB"'
FNR == 1 { side = (side == "" ? "S" : "T") }
{
    scope = $5
    if ($1 == "pg_catalog" && $2 == "pg_largeobject") scope = "lo"
    V[side, scope "_main"] += $6; V[side, scope "_fsm"] += $7
    V[side, scope "_toast"] += $8; V[side, scope "_idx"] += $9
    V[side, scope] += $6 + $7 + $8 + $9
    V[side, "rel"] += $6 + $7 + $8 + $9
}
function row(label, s, t) { printf "  %-40s %12s %12s %13s\n", label, hb(s), hb(t), sb(s - t) }
function cat(label, s, t) { n++; L[n] = label; D[n] = s - t; row(label, s, t) }
END {
    V["S", "db"] = sdb; V["T", "db"] = tdb
    V["S", "other"] = sall - V["S", "rel"]; V["T", "other"] = tall - V["T", "rel"]
    V["S", "files"] = sdb - sall - stemp; V["T", "files"] = tdb - tall - ttemp
    printf "  %-40s %12s %12s %13s\n", "Category", "SOURCE", "TARGET", "DELTA"
    printf "  %-40s %12s %12s %13s\n", "----------------------------------------", "------------", "------------", "-------------"
    row("Database size (pg_database_size)", sdb, tdb)
    print ""
    cat("In scope: heap", V["S", "in_main"], V["T", "in_main"])
    cat("In scope: FSM + VM", V["S", "in_fsm"], V["T", "in_fsm"])
    cat("In scope: TOAST", V["S", "in_toast"], V["T", "in_toast"])
    cat("In scope: indexes", V["S", "in_idx"], V["T", "in_idx"])
    cat("Out of filter scope (all forms)", V["S", "out"], V["T", "out"])
    cat("System catalogs", V["S", "sys"], V["T", "sys"])
    cat(sprintf("Large objects (%d / %d)", slo, tlo), V["S", "lo"], V["T", "lo"])
    cat("Sequences and other relations", V["S", "other"], V["T", "other"])
    cat("Temp relations of open sessions", stemp, ttemp)
    cat("Files outside relations", V["S", "files"], V["T", "files"])
    print ""
    total = sdb - tdb
    printf "  %sRanked contributors to the delta of %s%s\n", "\033[1m", sb(total), "\033[0m"
    for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++)
        if (abs(D[j]) > abs(D[i])) { t = D[i]; D[i] = D[j]; D[j] = t; t = L[i]; L[i] = L[j]; L[j] = t }
    for (i = 1; i <= n; i++) {
        if (D[i] == 0) continue
        share = (total != 0) ? sprintf("%6.1f%%", 100 * D[i] / total) : "     -"
        printf "  %2d. %-40s %13s  %s of delta\n", i, L[i], sb(D[i]), share
    }
}' "$WORKDIR/s_tables.tsv" "$WORKDIR/t_tables.tsv"

log_section "2. Cluster storage outside the database"
for side in SOURCE TARGET; do
    if [[ "$side" == SOURCE ]]; then conn="$SRC"; else conn="$TGT"; fi
    echo -e "  ${BOLD}${side}${NC}"
    if out=$(q_soft "$conn" "SELECT datname, CASE WHEN has_database_privilege(oid, 'CONNECT') THEN pg_database_size(oid) ELSE -1 END FROM pg_database WHERE datallowconn ORDER BY 2 DESC"); then
        printf '%s\n' "$out" | awk -F'\t' "$AWK_LIB"'
            { tot += ($2 > 0 ? $2 : 0); printf "    database %-34s %12s\n", $1, ($2 < 0 ? "no access" : hb($2)) }
            END { printf "    %-43s %12s\n", "all databases", hb(tot) }'
    else
        log_warn "Cannot list databases: $(soft_error)"
    fi
    if out=$(q_soft "$conn" "SELECT count(*), coalesce(sum(size), 0) FROM pg_ls_waldir()"); then
        printf '%s\n' "$out" | awk -F'\t' "$AWK_LIB"'{ printf "    %-43s %12s  (%d segments)\n", "pg_wal directory", hb($2), $1 }'
    else
        log_info "pg_wal size not readable (needs pg_monitor): $(soft_error)"
    fi
    if out=$(q_soft "$conn" "SELECT slot_name, slot_type, active, CASE WHEN pg_is_in_recovery() OR restart_lsn IS NULL THEN -1 ELSE pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)::bigint END FROM pg_replication_slots ORDER BY 4 DESC"); then
        if [[ -z "$out" ]]; then
            echo "    replication slots: none"
        else
            printf '%s\n' "$out" | awk -F'\t' "$AWK_LIB"'
                { printf "    slot %-30s %-8s active=%s  WAL held %s\n", $1, $2, $3, ($4 < 0 ? "-" : hb($4)) }'
        fi
    else
        log_info "Cannot read replication slots: $(soft_error)"
    fi
done

log_section "3. Top $TOP_N tables by size delta (in scope)"
echo "  Total = heap + FSM/VM + TOAST + indexes. Heap, TOAST and Index columns are SOURCE/TARGET ratios."
echo "  A heap ratio above 1 with matching row estimates means free space or dead tuples on the source."
echo ""
printf "  %-44s %10s %10s %11s %7s %7s %7s  %s\n" "Table" "Source" "Target" "Delta" "Heap" "TOAST" "Index" "Findings"
awk -F'\t' "$AWK_LIB"'
FNR == 1 { side = (side == "" ? "S" : "T") }
$5 == "sys" { next }
{
    k = $1 "." $2
    if (side == "S" && $5 == "out") next
    if (side == "S") { S[k] = 1 } else { T[k] = 1 }
    M[side, k] = $6; F[side, k] = $7; X[side, k] = $8; I[side, k] = $9
    R[side, k] = $10; LV[side, k] = $11; DD[side, k] = $12
    O[side, k] = $14; P[side, k] = $4; IC[side, k] = $15
    K[k] = 1
}
function big(a, b) { return a > 1.25 * b && a - b > 1048576 }
END {
    for (k in K) {
        st = M["S", k] + F["S", k] + X["S", k] + I["S", k]
        tt = M["T", k] + F["T", k] + X["T", k] + I["T", k]
        f = ""
        if (!(k in T)) f = "missing on target"
        else if (!(k in S)) f = "missing on source"
        else {
            sr = R["S", k]; tr = R["T", k]; rowdiff = 0
            if (sr < 0 || tr < 0 || (sr == 0 && M["S", k] > 0) || (tr == 0 && M["T", k] > 0))
                f = addf(f, "rows not analyzed")
            else if (sr > 1.25 * tr || tr > 1.25 * sr) {
                rowdiff = 1; f = addf(f, sprintf("rows %.0f vs %.0f", sr, tr))
            }
            if (big(M["S", k], M["T", k])) f = addf(f, rowdiff ? "heap larger on source" : "heap bloat on source")
            if (big(M["T", k], M["S", k])) f = addf(f, "heap larger on target")
            if (big(X["S", k], X["T", k])) f = addf(f, "TOAST larger on source")
            if (big(X["T", k], X["S", k])) f = addf(f, "TOAST larger on target")
            if (IC["S", k] > IC["T", k]) f = addf(f, sprintf("indexes %d vs %d", IC["S", k], IC["T", k]))
            else if (big(I["S", k], I["T", k])) f = addf(f, "index bloat on source")
            else if (big(I["T", k], I["S", k])) f = addf(f, "indexes larger on target")
            if (ff(O["S", k]) != ff(O["T", k])) f = addf(f, "fillfactor " ff(O["S", k]) " vs " ff(O["T", k]))
            if (P["S", k] != P["T", k]) f = addf(f, "persistence " P["S", k] " vs " P["T", k])
        }
        sd = deadpct(LV["S", k], DD["S", k]); td = deadpct(LV["T", k], DD["T", k])
        if (sd >= 20) f = addf(f, sprintf("source %.0f%% dead tuples", sd))
        if (td >= 20) f = addf(f, sprintf("target %.0f%% dead tuples", td))
        printf "%.0f\t  %-44s %10s %10s %11s %7s %7s %7s  %s\n", abs(st - tt), k, hb(st), hb(tt), sb(st - tt),
            ratio(M["S", k], M["T", k]), ratio(X["S", k], X["T", k]), ratio(I["S", k], I["T", k]), f
    }
}' "$WORKDIR/s_tables.tsv" "$WORKDIR/t_tables.tsv" | sort -t$'\t' -k1,1nr | head -n "$TOP_N" | cut -f2-

log_section "4. Dead tuples (top $TOP_N per side, user tables)"
echo "  n_live_tup and n_dead_tup come from the statistics collector. They are estimates."
for side in SOURCE TARGET; do
    if [[ "$side" == SOURCE ]]; then f="$WORKDIR/s_tables.tsv"; else f="$WORKDIR/t_tables.tsv"; fi
    echo ""
    echo -e "  ${BOLD}${side}${NC}"
    printf "  %-44s %10s %14s %14s %7s %12s\n" "Table" "Heap" "Live tuples" "Dead tuples" "Dead%" "Last vacuum"
    awk -F'\t' "$AWK_LIB"'
        $5 != "sys" && $12 > 0 {
            printf "%.0f\t  %-44s %10s %14.0f %14.0f %6.1f%% %12s\n", $12, $1 "." $2, hb($6), $11, $12, deadpct($11, $12), $13
        }' "$f" | sort -t$'\t' -k1,1nr | head -n "$TOP_N" | cut -f2- | grep . || echo "  (no dead tuples reported)"
done

log_section "5. Indexes (in scope)"
awk -F'\t' -v top="$TOP_N" -v hdr="${BOLD}" -v nc="${NC}" "$AWK_LIB"'
FNR == 1 { side = (side == "" ? "S" : "T") }
{
    k = $1 "." $2
    if (side == "S" && $4 == "out") next
    Z[side, k] = $5; V[side, k] = $6; TB[k] = $1 "." $3; AM[k] = $9; O[side, k] = $10
    if (side == "S") S[k] = 1; else T[k] = 1
    K[k] = 1
}
function flush(title, n,   i, j, t) {
    for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++)
        if (A[j] > A[i]) { t = A[i]; A[i] = A[j]; A[j] = t; t = Ln[i]; Ln[i] = Ln[j]; Ln[j] = t }
    for (i = 1; i <= n && i <= top; i++) print Ln[i]
    if (n > top) printf "  ... %d more\n", n - top
    if (n == 0) print "  (none)"
}
END {
    printf "\n  %sSize delta for indexes on both sides (top %d)%s\n", hdr, top, nc
    printf "  %-50s %-8s %10s %10s %11s %7s\n", "Index", "Type", "Source", "Target", "Delta", "Ratio"
    n = 0
    for (k in K) if ((k in S) && (k in T)) {
        n++; A[n] = abs(Z["S", k] - Z["T", k])
        Ln[n] = sprintf("  %-50s %-8s %10s %10s %11s %7s", k, AM[k], hb(Z["S", k]), hb(Z["T", k]), sb(Z["S", k] - Z["T", k]), ratio(Z["S", k], Z["T", k]))
    }
    flush("", n)

    printf "\n  %sOn SOURCE, missing on TARGET%s\n", hdr, nc
    n = 0; tot = 0
    for (k in K) if ((k in S) && !(k in T)) {
        n++; A[n] = Z["S", k]; tot += Z["S", k]
        Ln[n] = sprintf("  %-50s %-8s %10s  on %s", k, AM[k], hb(Z["S", k]), TB[k])
    }
    flush("", n)
    if (n > 0) printf "  Total: %d index(es), %s\n", n, hb(tot)

    printf "\n  %sOn TARGET, missing on SOURCE%s\n", hdr, nc
    n = 0; tot = 0
    for (k in K) if (!(k in S) && (k in T)) {
        n++; A[n] = Z["T", k]; tot += Z["T", k]
        Ln[n] = sprintf("  %-50s %-8s %10s  on %s", k, AM[k], hb(Z["T", k]), TB[k])
    }
    flush("", n)
    if (n > 0) printf "  Total: %d index(es), %s\n", n, hb(tot)

    printf "\n  %sInvalid indexes (indisvalid = false)%s\n", hdr, nc
    n = 0
    for (k in K) for (sd = 1; sd <= 2; sd++) {
        s = (sd == 1) ? "S" : "T"
        if (V[s, k] == "f") {
            n++; A[n] = Z[s, k]
            Ln[n] = sprintf("  %-50s %-8s %10s  on %s", k, AM[k], hb(Z[s, k]), (s == "S" ? "SOURCE" : "TARGET"))
        }
    }
    flush("", n)
}' "$WORKDIR/s_indexes.tsv" "$WORKDIR/t_indexes.tsv"

log_section "6. Storage parameters (in scope, on both sides)"
printf "  %-50s %-10s %-30s %-30s\n" "Object" "Kind" "SOURCE" "TARGET"
{
    awk -F'\t' '
        FNR == 1 { side = (side == "" ? "S" : "T") }
        $5 == "sys" || (side == "S" && $5 == "out") { next }
        { k = $1 "." $2; O[side, k] = $14 " persistence=" $4; Z[side, k] = $6; if (side == "S") S[k] = 1; else T[k] = 1 }
        END { for (k in S) if ((k in T) && O["S", k] != O["T", k])
            printf "%.0f\t  %-50s %-10s %-30s %-30s\n", Z["S", k], k, "table", O["S", k], O["T", k] }
    ' "$WORKDIR/s_tables.tsv" "$WORKDIR/t_tables.tsv"
    awk -F'\t' '
        FNR == 1 { side = (side == "" ? "S" : "T") }
        side == "S" && $4 == "out" { next }
        { k = $1 "." $2; O[side, k] = $10; Z[side, k] = $5; if (side == "S") S[k] = 1; else T[k] = 1 }
        END { for (k in S) if ((k in T) && O["S", k] != O["T", k])
            printf "%.0f\t  %-50s %-10s %-30s %-30s\n", Z["S", k], k, "index", O["S", k], O["T", k] }
    ' "$WORKDIR/s_indexes.tsv" "$WORKDIR/t_indexes.tsv"
} > "$WORKDIR/reloptions.tsv"
RELOPT_N=$(grep -c . "$WORKDIR/reloptions.tsv" || true)
if (( RELOPT_N == 0 )); then
    echo "  (no differences in reloptions or persistence)"
else
    sort -t$'\t' -k1,1nr "$WORKDIR/reloptions.tsv" | head -n "$TOP_N" | cut -f2-
    (( RELOPT_N > TOP_N )) && echo "  ... $((RELOPT_N - TOP_N)) more"
fi

log_section "7. TOAST compression"
printf "  %-40s %-14s %-14s\n" "" "SOURCE" "TARGET"
printf "  %-40s %-14s %-14s\n" "default_toast_compression" "$S_TOASTDEF" "$T_TOASTDEF"
if [[ "$S_TOASTDEF" != "$T_TOASTDEF" ]]; then
    log_warn "The defaults differ. COPY rewrites each value with the TARGET method, so TOAST size can differ in both directions."
fi
(( S_VERNUM < 140000 )) && log_info "SOURCE is older than PostgreSQL 14: all compressed values use pglz."
echo ""
awk -F'\t' -v top="$TOP_N" -v sdef="$S_TOASTDEF" -v tdef="$T_TOASTDEF" '
FNR == 1 { side = (side == "" ? "S" : "T") }
{
    k = $1 "." $2 "." $3; ST[side, k] = $5; CP[side, k] = $6; TY[k] = $4
    if (side == "S") S[k] = 1; else T[k] = 1
    if ($6 != "default") EX[side]++
    N[side]++
}
END {
    printf "  Toastable columns in scope: SOURCE %d, TARGET %d\n", N["S"], N["T"]
    printf "  Columns with an explicit compression method: SOURCE %d, TARGET %d\n", EX["S"] + 0, EX["T"] + 0
    n = 0
    for (k in S) if ((k in T) && (ST["S", k] != ST["T", k] || CP["S", k] != CP["T", k])) {
        n++
        if (n == 1) printf "\n  %-56s %-24s %-24s\n", "Column with different storage/compression", "SOURCE", "TARGET"
        if (n <= top) printf "  %-56s %-24s %-24s\n", k, ST["S", k] "/" CP["S", k], ST["T", k] "/" CP["T", k]
    }
    if (n > top) printf "  ... %d more\n", n - top
    if (n == 0) print "  No column has a different attstorage or attcompression setting."
}' "$WORKDIR/s_columns.tsv" "$WORKDIR/t_columns.tsv"

pick_tables() {
    awk -F'\t' -v mode="$1" '
        FNR == 1 { side = (side == "" ? "S" : "T") }
        $5 != "in" { next }
        { k = $1 "." $2; Q[k] = $16; M[side, k] = $6; X[side, k] = $8; R[side, k] = $10; if (side == "S") S[k] = 1; else T[k] = 1 }
        END { for (k in S) if (k in T) {
            v = (mode == "toast") ? X["S", k] : M["S", k] - M["T", k]
            if (v < 0) v = -v
            if (v > 0) printf "%.0f\t%s\t%s\t%.0f\t%.0f\t%.0f\t%.0f\n", v, k, Q[k], M["S", k], M["T", k], R["S", k], R["T", k]
        } }
    ' "$WORKDIR/s_tables.tsv" "$WORKDIR/t_tables.tsv" | sort -t$'\t' -k1,1nr | head -n "$2" | cut -f2-
}

sample_pct() {
    awk -v main="$1" -v rows="$2" -v bs="$3" -v want="$SAMPLE_ROWS" 'BEGIN {
        pages = main / bs
        if (pages < 1) { print "100"; exit }
        rpp = (rows > 0) ? rows / pages : 10
        if (rpp < 1) rpp = 1
        pct = 100 * (1.5 * want / rpp) / pages
        if (pct > 100) pct = 100
        if (pct < 0.0001) pct = 0.0001
        printf "%.4f", pct
    }'
}

if (( SAMPLE_TABLES > 0 )); then
    echo ""
    echo -e "  ${BOLD}Sampled compression of stored values (up to $SAMPLE_ROWS rows per table, TABLESAMPLE SYSTEM)${NC}"
    if (( S_VERNUM < 140000 || T_VERNUM < 140000 )); then
        log_info "pg_column_compression() needs PostgreSQL 14 on both sides. Sampling skipped."
    else
        echo "  'none' means the value is stored without compression, inline or out of line."
        printf "  %-50s %-7s %-40s %12s\n" "Column" "Side" "Methods" "Avg stored"
        while IFS=$'\t' read -r key qname s_main t_main s_rows t_rows; do
            [[ -z "$key" ]] && continue
            cols=$(awk -F'\t' -v k="$key" '$1 "." $2 == k { print $7 "\t" $8 }' "$WORKDIR/s_columns.tsv")
            [[ -z "$cols" ]] && continue
            collist=$(printf '%s\n' "$cols" | cut -f1 | paste -sd, -)
            unions=$(printf '%s\n' "$cols" | awk -F'\t' '{
                printf "%sSELECT %s, coalesce(pg_column_compression(%s)::text, '\''none'\''), count(*), sum(pg_column_size(%s)) FROM s WHERE %s IS NOT NULL GROUP BY 2",
                    (NR > 1 ? " UNION ALL " : ""), $2, $1, $1, $1 }')
            for side in SOURCE TARGET; do
                if [[ "$side" == SOURCE ]]; then
                    conn="$SRC"; pct=$(sample_pct "$s_main" "$s_rows" "$S_BS")
                else
                    conn="$TGT"; pct=$(sample_pct "$t_main" "$t_rows" "$T_BS")
                fi
                sql="WITH s AS MATERIALIZED (SELECT $collist FROM $qname TABLESAMPLE SYSTEM ($pct) LIMIT $SAMPLE_ROWS) $unions"
                if out=$(q_soft "$conn" "$sql"); then
                    printf '%s\n' "$out" | awk -F'\t' -v t="$key" -v sd="$side" "$AWK_LIB"'
                        NF >= 4 { nr++; C[$1] += $3; B[$1] += $4; MC[$1, $2] += $3; if (!($2 in MS)) { MS[$2] = 1; ML[++nm] = $2 } }
                        END {
                            if (nr == 0) { printf "%s\t%s\t  %-50s %-7s %-40s\n", t, sd, t, sd, "(no non-null values in sample)"; exit }
                            for (c in C) {
                                m = ""
                                for (i = 1; i <= nm; i++) if (MC[c, ML[i]] > 0) m = m sprintf("%s %.0f%%  ", ML[i], 100 * MC[c, ML[i]] / C[c])
                                printf "%s\t%s\t  %-50s %-7s %-40s %12s\n", t "." c, sd, t "." c, sd, m, hb(B[c] / C[c])
                            }
                        }'
                else
                    printf '%s\t%s\t' "$key" "$side"
                    log_warn "$key on $side: sample failed: $(soft_error)"
                fi
            done
        done <<< "$(pick_tables toast "$SAMPLE_TABLES")" | sort -t$'\t' -k1,1 -k2,2 | cut -f3-
    fi
fi

if (( PGSTATTUPLE_N > 0 )); then
    log_section "8. pgstattuple_approx (top $PGSTATTUPLE_N tables by heap delta)"
    S_PST=$(q_soft "$SRC" "SELECT quote_ident(n.nspname) FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'pgstattuple'") || S_PST=""
    T_PST=$(q_soft "$TGT" "SELECT quote_ident(n.nspname) FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'pgstattuple'") || T_PST=""
    [[ -z "$S_PST" ]] && log_info "pgstattuple is not installed on SOURCE."
    [[ -z "$T_PST" ]] && log_info "pgstattuple is not installed on TARGET."
    if [[ -n "$S_PST" || -n "$T_PST" ]]; then
        echo "  Free = reusable free space in the heap. Dead = space held by dead tuples."
        printf "  %-44s %-7s %10s %12s %7s %12s %7s\n" "Table" "Side" "Heap" "Free" "Free%" "Dead" "Dead%"
        while IFS=$'\t' read -r key qname s_main t_main _ _; do
            [[ -z "$key" ]] && continue
            lit="${qname//\'/\'\'}"
            for side in SOURCE TARGET; do
                if [[ "$side" == SOURCE ]]; then conn="$SRC"; fs="$S_PST"; heap="$s_main"; else conn="$TGT"; fs="$T_PST"; heap="$t_main"; fi
                [[ -z "$fs" ]] && continue
                if out=$(q_soft "$conn" "SELECT approx_free_space, approx_free_percent, dead_tuple_len, dead_tuple_percent FROM ${fs}.pgstattuple_approx('${lit}'::regclass)"); then
                    printf '%s\n' "$out" | awk -F'\t' -v t="$key" -v sd="$side" -v h="$heap" "$AWK_LIB"'
                        { printf "  %-44s %-7s %10s %12s %6.1f%% %12s %6.1f%%\n", t, sd, hb(h), hb($1), $2, hb($3), $4 }'
                else
                    log_warn "$key on $side: pgstattuple_approx failed: $(soft_error)"
                fi
            done
        done <<< "$(pick_tables heap "$PGSTATTUPLE_N")"
    fi
fi

echo ""
exit 0
