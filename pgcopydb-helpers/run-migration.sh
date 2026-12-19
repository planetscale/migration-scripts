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
# wal2json: same decision as preflight check 18 (see wal2json-probe.sh). Lines for a run that
# goes ahead are logged below; a run that stops has no log yet, so those go to stderr.
W2J_LOG_LINES=()
if [ "$OUTPUT_PLUGIN" = "wal2json" ]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    source "$SCRIPT_DIR/filters-lib.sh"
    source "$SCRIPT_DIR/wal2json-probe.sh"
    [ -f "$FILTER_FILE" ] && parse_filters_ini "$FILTER_FILE"
    W2J=$(wal2json_numbers_check "$PGCOPYDB_SOURCE_PGURI" "$(schema_clause "n.nspname")" "$(table_clause "n.nspname" "c.relname")")
    W2J_HEAD=${W2J%%$'\n'*}
    W2J_LEVEL=${W2J_HEAD%%|*}; W2J_ACTION=${W2J_HEAD#*|}; W2J_ACTION=${W2J_ACTION%%|*}
    W2J_MSG=${W2J_HEAD#*|}; W2J_MSG=${W2J_MSG#*|}
    case "$W2J_ACTION" in
        flag) PLUGIN_ARGS+=(--wal2json-numeric-as-string) ;;
        noflag) ;;
        *)
            echo "ERROR: wal2json numbers: $W2J_MSG" >&2
            if [ "$W2J" != "$W2J_HEAD" ]; then printf '%s\n' "${W2J#*$'\n'}" >&2; fi
            echo "ERROR: not starting the migration." >&2
            exit 1 ;;
    esac
    if [ "$W2J_LEVEL" = "PASS" ]; then
        W2J_LOG_LINES+=("wal2json check: $W2J_MSG")
    else
        W2J_LOG_LINES+=("WARN: wal2json numbers: $W2J_MSG")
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
    # ${a[@]+"${a[@]}"}: an empty array is unbound under set -u in bash <= 4.3.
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
