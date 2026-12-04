#!/bin/bash
#
# Usage: ~/run-migration.sh
#
# Starts a pgcopydb clone --follow migration in a new timestamped directory.
# Creates ~/migration_YYYYMMDD-HHMMSS/, enables core dumps, and logs all
# output to migration.log. Intended to be run via start-migration-screen.sh.
#
set -eo pipefail

# --- Load environment ---
if [ ! -f ~/.env ]; then
    echo "ERROR: ~/.env not found. Create it from the template:" >&2
    echo "  cp ~/env-template ~/.env && chmod 600 ~/.env" >&2
    exit 1
fi
set +u
set -a
source ~/.env
set +a
set -u

if [ -z "${PGCOPYDB_SOURCE_PGURI:-}" ] || [ -z "${PGCOPYDB_TARGET_PGURI:-}" ]; then
    echo "ERROR: PGCOPYDB_SOURCE_PGURI and PGCOPYDB_TARGET_PGURI must be set in ~/.env"
    exit 1
fi

if [ -z "${PUBLICATION_NAME:-}" ]; then
    echo "ERROR: PUBLICATION_NAME must be set in ~/.env"
    echo "  Add: export PUBLICATION_NAME=migration_pub"
    exit 1
fi
# --- loaded ---

# --- Locate pgcopydb: prefer PATH, else highest-versioned PG install ---
find_pgcopydb() {
    local bin
    if bin=$(command -v pgcopydb 2>/dev/null); then
        echo "$bin"; return 0
    fi
    bin=$(ls -d /usr/lib/postgresql/*/bin/pgcopydb 2>/dev/null | sort -rV | head -n1 || true)
    if [ -n "$bin" ] && [ -x "$bin" ]; then
        echo "$bin"; return 0
    fi
    return 1
}
PGCOPYDB_BIN=$(find_pgcopydb) || { echo "ERROR: pgcopydb not found on PATH or under /usr/lib/postgresql/*/bin" >&2; exit 1; }
# --- located ---

MIGRATION_DIR=~/migration_$(date +%Y%m%d-%H%M%S)
LOGFILE=$MIGRATION_DIR/migration.log

# Tunables come from ~/.env. See env-template for the full list.
FILTER_FILE="${FILTER_FILE:-$HOME/filters.ini}"
TABLE_JOBS="${TABLE_JOBS:-8}"
INDEX_JOBS="${INDEX_JOBS:-6}"
SPLIT_TABLES_LARGER_THAN="${SPLIT_TABLES_LARGER_THAN:-50GB}"
OUTPUT_PLUGIN="${OUTPUT_PLUGIN:-pgoutput}"

PLUGIN_ARGS=(--plugin "$OUTPUT_PLUGIN")
# pgcopydb only accepts --publication with pgoutput; with wal2json it exits at startup.
if [ "$OUTPUT_PLUGIN" = "pgoutput" ]; then
    PLUGIN_ARGS+=(--publication "$PUBLICATION_NAME")
fi
# --wal2json-numeric-as-string is added only when the probe below reports wal2json 2.6+.
# An older wal2json rejects the option at START_REPLICATION after the whole copy.

# Fail fast, before the copy, if the source's wal2json cannot keep numbers exact.
# Same probe + large-value scan as preflight-check.sh check 18. Here:
#   - wal2json 2.6+: add --wal2json-numeric-as-string and continue.
#   - wal2json older than 2.6, no in-scope values above 2^53: WARN, run without the flag.
#   - wal2json older than 2.6, values above 2^53: FAIL, unless WAL2JSON_PROBE_SKIP=1
#     (exactly 1), which warns, logs the skip, and runs without the flag (accept rounding).
#   - wal2json missing or not allowed, or WAL2JSON_PROBE_TIMEOUT invalid: FAIL, never skippable.
#   - the probe timed out on an open transaction, or no replication slot is free: FAIL, because
#     pgcopydb would hit the same wall, unless WAL2JSON_PROBE_SKIP=1, which warns,
#     records the skip in migration.log and starts anyway (without the flag).
#   - no REPLICATION/rds_replication, or another probe error: warning, the run continues.
# Lines for a run that goes ahead are printed once, from the logged block below, so they reach
# the terminal and migration.log. Lines for a run that stops go to stderr (there is no log yet).
W2J_LOG_LINES=()
if [ "$OUTPUT_PLUGIN" = "wal2json" ]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    if [ -f "$SCRIPT_DIR/wal2json-probe.sh" ]; then
        source "$SCRIPT_DIR/wal2json-probe.sh"
        W2J=$(wal2json_probe "$PGCOPYDB_SOURCE_PGURI")
        W2J_STATUS=${W2J%%|*}; W2J_KIND=${W2J#*|}; W2J_KIND=${W2J_KIND%%|*}
        W2J_DETAIL=${W2J#*|}; W2J_DETAIL=${W2J_DETAIL#*|}
        W2J_SKIP="${WAL2JSON_PROBE_SKIP:-}"
        case "$W2J_STATUS|$W2J_KIND" in
            PASS\|*)
                PLUGIN_ARGS+=(--wal2json-numeric-as-string)
                W2J_LOG_LINES+=("wal2json check: $W2J_DETAIL") ;;
            FAIL\|old_version)
                if [ -f "$SCRIPT_DIR/filters-lib.sh" ]; then
                    source "$SCRIPT_DIR/filters-lib.sh"
                    [ -f "$FILTER_FILE" ] && parse_filters_ini "$FILTER_FILE"
                    BIG=$(wal2json_large_numbers "$PGCOPYDB_SOURCE_PGURI" "$(schema_clause "n.nspname")" "$(table_clause "n.nspname" "c.relname")")
                else
                    BIG=$(wal2json_large_numbers "$PGCOPYDB_SOURCE_PGURI" "" "")
                fi
                if [[ "$BIG" == ERROR* ]]; then
                    echo "ERROR: wal2json numbers: could not scan in-scope bigint/numeric columns (${BIG#ERROR|}) and source wal2json < 2.6" >&2
                    echo "ERROR: not starting the migration." >&2
                    exit 1
                fi
                BIG_COUNT=${BIG%%|*}
                BIG_REST=${BIG#*|}
                BIG_EXAMPLE=${BIG_REST%%|*}
                BIG_MAX=${BIG_REST#*|}
                if [ "${BIG_COUNT:-0}" -gt 0 ]; then
                    if [ "$W2J_SKIP" = "1" ]; then
                        W2J_LOG_LINES+=("WARN: wal2json probe skipped by WAL2JSON_PROBE_SKIP=1 (reason: old_version): ${BIG_EXAMPLE} max ${BIG_MAX} > 2^53 — accepting rounding")
                    else
                        W2J_FAIL_TEXT=$(wal2json_old_with_big_text "$BIG_EXAMPLE" "$BIG_MAX")
                        echo "ERROR: wal2json numbers: ${W2J_FAIL_TEXT%%$'\n'*}" >&2
                        printf '%s\n' "${W2J_FAIL_TEXT#*$'\n'}" >&2
                        if [ -n "$W2J_SKIP" ]; then
                            echo "ERROR: WAL2JSON_PROBE_SKIP is not 1 (got: '$W2J_SKIP'), so it was ignored: set WAL2JSON_PROBE_SKIP=1 to accept rounding." >&2
                        fi
                        echo "ERROR: not starting the migration." >&2
                        exit 1
                    fi
                else
                    W2J_LOG_LINES+=("WARN: source wal2json is older than 2.6, but no bigint/numeric values above 2^53 in scope — running without --wal2json-numeric-as-string (upgrade before your data grows past 2^53)")
                fi ;;
            FAIL\|*)
                echo "ERROR: wal2json check: $W2J_DETAIL" >&2
                if [ -n "$W2J_SKIP" ]; then
                    case "$W2J_KIND" in
                        not_installed) W2J_WHY="wal2json is not installed on the source, so pgcopydb cannot use it either" ;;
                        not_allowed)   W2J_WHY="the source does not allow wal2json as an output plugin, so pgcopydb cannot use it either" ;;
                        bad_timeout)   W2J_WHY="fix WAL2JSON_PROBE_TIMEOUT first" ;;
                        *)             W2J_WHY="the probe failed: $W2J_KIND" ;;
                    esac
                    if [ "$W2J_SKIP" = "1" ]; then
                        echo "ERROR: WAL2JSON_PROBE_SKIP=1 was ignored: this FAIL is never skippable ($W2J_WHY). The skip only covers a probe timeout, full replication slots, or old wal2json with values above 2^53." >&2
                    else
                        echo "ERROR: WAL2JSON_PROBE_SKIP is not 1 (got: '$W2J_SKIP'), so it was ignored: this FAIL is never skippable anyway ($W2J_WHY)." >&2
                    fi
                fi
                echo "ERROR: not starting the migration." >&2
                exit 1 ;;
            WARN\|timeout|WARN\|slots_full)
                if [ "$W2J_SKIP" = "1" ]; then
                    W2J_LOG_LINES+=("WARN: wal2json probe skipped by WAL2JSON_PROBE_SKIP=1 (reason: $W2J_KIND): $W2J_DETAIL")
                    W2J_LOG_LINES+=("WARN: starting without knowing whether the source's wal2json supports numeric-data-types-as-string.")
                else
                    echo "ERROR: wal2json check: $W2J_DETAIL" >&2
                    [ -n "$W2J_SKIP" ] && echo "ERROR: WAL2JSON_PROBE_SKIP is not 1 (got: '$W2J_SKIP'), so it was ignored: only WAL2JSON_PROBE_SKIP=1 skips a probe timeout or full replication slots." >&2
                    echo "ERROR: not starting the migration. Fix the cause and rerun, or set WAL2JSON_PROBE_SKIP=1 to start anyway." >&2
                    exit 1
                fi ;;
            *)
                W2J_LOG_LINES+=("WARN: wal2json check: $W2J_DETAIL") ;;
        esac
    else
        W2J_LOG_LINES+=("WARN: $SCRIPT_DIR/wal2json-probe.sh not found; skipping the wal2json version check")
    fi
fi

mkdir -p "$MIGRATION_DIR"
cd "$MIGRATION_DIR"
# Core dumps help debug rare native crashes; not required for a successful migrate.
# SSM sessions often cannot raise the core ulimit — do not abort if this fails.
if ! ulimit -c unlimited 2>/dev/null; then
    echo "WARN: could not raise core ulimit (common under SSM); continuing without core dumps" >&2
fi
if ! echo "$MIGRATION_DIR/core.%e.%p" | sudo tee /proc/sys/kernel/core_pattern; then
    echo "WARN: could not set kernel.core_pattern; continuing without core dumps" >&2
fi

{
    echo ""
    echo "=========================================="
    echo "Starting clone --follow at $(date)"
    echo "Plugin: ${PLUGIN_ARGS[*]:1} | table-jobs: $TABLE_JOBS | index-jobs: $INDEX_JOBS"
    if [ "$OUTPUT_PLUGIN" = "pgoutput" ]; then
        echo "Publication: $PUBLICATION_NAME"
    fi
    # ${a[@]+"${a[@]}"}: an empty array is "unbound" under set -u in bash <= 4.3 (e.g. pgoutput runs).
    for w2j_line in ${W2J_LOG_LINES[@]+"${W2J_LOG_LINES[@]}"}; do echo "$w2j_line"; done
    echo "Split tables larger than: $SPLIT_TABLES_LARGER_THAN | filter: $FILTER_FILE"
    echo "=========================================="

    "$PGCOPYDB_BIN" clone \
        --follow \
        "${PLUGIN_ARGS[@]}" \
        --verbose \
        --source "$PGCOPYDB_SOURCE_PGURI" \
        --target "$PGCOPYDB_TARGET_PGURI" \
        --filter "$FILTER_FILE" \
        --no-owner \
        --no-acl \
        --skip-db-properties \
        --table-jobs "$TABLE_JOBS" \
        --index-jobs "$INDEX_JOBS" \
        --split-tables-larger-than "$SPLIT_TABLES_LARGER_THAN" \
        --split-max-parts "$TABLE_JOBS" \
        --dir "$MIGRATION_DIR"

    EXIT_CODE=$?
    echo "Clone completed at $(date) - Exit code: $EXIT_CODE"
    exit "$EXIT_CODE"
} 2>&1 | tee -a "$LOGFILE"
