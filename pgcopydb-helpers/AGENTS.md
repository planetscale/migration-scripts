# AGENTS.md

This file provides guidance to AI coding assistants (Claude Code, Cursor, Copilot, etc.) when helping with pgcopydb migrations using these scripts.

## Overview

These scripts run on a **migration instance** (EC2 or GCP Compute) that sits between the source PostgreSQL database and the [PlanetScale for Postgres](https://planetscale.com/docs/postgres/) target. The instance has pgcopydb installed and network access to both databases.

All scripts read their configuration from `~/.env`. This repo owns the reference copy: `env-template`. The user copies it to `~/.env` and edits the values:

```bash
cp ~/env-template ~/.env
chmod 600 ~/.env
```

```bash
export PGCOPYDB_SOURCE_PGURI='postgresql://user:pass@source-host:5432/dbname'
export PGCOPYDB_TARGET_PGURI='postgresql://user:pass@target-host:5432/dbname'

export TABLE_JOBS=8                       # parallel COPY workers
export INDEX_JOBS=6                       # parallel index build workers
export SPLIT_TABLES_LARGER_THAN=50GB      # copy larger tables in parts
export OUTPUT_PLUGIN=pgoutput             # logical decoding plugin for CDC
export PUBLICATION_NAME=migration_pub     # existing publication for pgoutput
export FILTER_FILE=~/filters.ini          # pgcopydb filter file

#export SLACK_WEBHOOK_URL='https://hooks.slack.com/services/...'  # optional
```

Each script applies the same default if a variable is unset, with the form `TABLE_JOBS="${TABLE_JOBS:-8}"`. To add a new tunable, edit `env-template`, the scripts that use it, the Configuration table below, and the Script Configuration table in `README.md`.

`PUBLICATION_NAME` is the one exception: it has **no fallback**. `run-migration.sh`, `resume-migration.sh` and `resume-cdc.sh` exit 1 next to the connection-string check if it is unset or empty, because pgcopydb requires the publication to already exist and there is no sensible default to invent. An instance whose `~/.env` predates the variable must add it before those scripts will run.

The `pgcopydb-templates/` templates no longer create `~/.env`. They copy the whole `pgcopydb-helpers/` directory to `/home/ubuntu/`, so `env-template` arrives with the scripts and the user makes `~/.env` from it. Do not add `.env` generation back to a template.

`env-template` cannot be named `.env` in this repo. `.gitignore` blocks that name to keep credentials out of git, and the templates deploy with `cp -r pgcopydb-helpers/* /home/ubuntu/`, where the shell glob `*` does not match dotfiles.

Every script that sources `~/.env` first checks that the file exists and, if not, prints the `cp ~/env-template ~/.env` command and exits 1. Keep that guard in any new script that reads `~/.env`.

## Script Reference

Scripts are organized by migration phase: preparation, execution, monitoring, recovery, and cutover.

---

### Pre-Migration

#### `compare-pg-params.sh`

Compares performance-relevant PostgreSQL parameters between source and target databases. Reports differences across 8 categories (resource usage, query tuning, WAL, connections, replication, autovacuum, statistics, memory) and flags which parameters require a restart vs reload to change.

```bash
~/compare-pg-params.sh
```

**When to use:** Before migration, to identify parameter differences that could cause performance regressions on the target. Share the output with PlanetScale to tune the target cluster. See [Cluster configuration parameters](https://planetscale.com/docs/postgres/cluster-configuration/parameters) for the full list of tunable settings.

**Requires:** `PGCOPYDB_SOURCE_PGURI`, `PGCOPYDB_TARGET_PGURI`

**Read-only** — connects with `default_transaction_read_only=on`, a statement timeout, and a lock timeout; makes no modifications.

---

#### `verify-migration.sh`

Verifies that all data was copied correctly from source to target after a migration. Runs 11 checks covering schema, row counts, sequences, and data spot-checks — without full table scans. Safe for multi-TB databases; typically completes in under 2 minutes.

```bash
~/verify-migration.sh
~/verify-migration.sh --row-count-tolerance 1 --exact-count-tables 20
```

**Checks performed:**
- **Schema:** tables, columns (type/nullable/default), indexes, constraints (PK/FK/UNIQUE/CHECK), views, functions/procedures
- **Row counts:** fast estimates via `pg_class.reltuples` (no table scan), with configurable % tolerance
- **Sequences:** presence and `last_value` comparison
- **Data spot-check:** `MIN`/`MAX` on PK columns of the largest tables (index seeks only — no scan)
- **Exact row counts:** random sample of up to 10 tables ≤ 10 GB with real `COUNT(*)` and per-table timeout
- **Extensions:** presence and version match

**Options:**

| Flag | Default | Description |
|------|---------|-------------|
| `--row-count-tolerance <pct>` | 5 | Allowed % difference for `pg_class` row estimates |
| `--spot-check-tables <n>` | 20 | Number of tables for MIN/MAX spot-check |
| `--no-spot-check` | — | Skip MIN/MAX spot-check entirely |
| `--exact-count-tables <n>` | 10 | Tables to exact-count (0 = skip) |
| `--exact-count-max-gb <n>` | 10 | Max table size in GB for exact count |
| `--exact-count-timeout <s>` | 120 | Per-table `COUNT(*)` timeout in seconds |
| `--filters <path>` | `~/filters.ini` | Path to the filters.ini used to scope checks to migrated objects (required; errors out if absent) |

**filters.ini awareness:** The migration only copies the subset of objects allowed by `~/filters.ini`, so this script scopes every check to that same subset — otherwise intentionally-excluded objects (e.g. Supabase's `auth`, `storage`, `realtime` schemas) report as "missing in target" false positives, and the exact-count sampler can even flag an excluded table as confirmed data loss. It honors `[exclude-schema]`/`[include-only-schema]` (all checks), `[exclude-table]`/`[include-only-table]` (table, column, index, constraint, row-count, spot-check, and exact-count checks), and `[exclude-extension]` (every check, not just the extensions one), using the same interpretation as `preflight-check.sh`. The active scope is printed in the header. filters.ini is **required** — verify uses the same scope the migration ran with, so it errors out if the file is absent; to compare everything, use a filters.ini with no scope sections. With no scope sections every clause collapses to the empty string, so the SQL is identical to a filter-unaware comparison.

**Dependency scoping:** pgcopydb never creates an object whose parent was filtered out, so verify also excludes objects that are *indirectly* out of scope. These are the bulk of the false alarms, because the object's own name matches nothing in filters.ini:

- a sequence owned by an excluded table (`serial`/identity); standalone sequences are never dropped by this rule
- a foreign key whose *referenced* table is excluded, even when the FK's own table is fully in scope — typically a cross-schema FK into an excluded schema
- a view reading an excluded relation, transitively: a view on an excluded table takes the view built on *that* view with it. The columns check needs the same rule, since `information_schema.columns` reports view columns and would otherwise return them as "missing columns"
- everything an `[exclude-extension]` entry owns: its tables, columns, indexes, constraints, views, sequences and routines

These exclusions are silent — no per-object "skipped" accounting. Objects that *were* in scope and are genuinely absent still FAIL.

**`include-only-table` skips:** in this mode pgcopydb copies the listed tables plus their own indexes, constraints and sequences, but not the views, routines or standalone sequences that merely share those schemas. Comparing those would false-alarm, so checks 6 (views), 7 (functions) and 9 (sequences) are skipped, with the reason in the section header. Everything else stays scoped to the listed tables.


**When to use:** After `pgcopydb` finishes the initial COPY phase and before enabling CDC or cutting over. Run it multiple times — exact-count tables are chosen randomly, so repeated runs cover more tables.

**Interpreting row count mismatches:** `pg_class.reltuples` estimates are only refreshed by `ANALYZE`. Run `ANALYZE` on both DBs before running this script for the most accurate estimates. If target shows _more_ rows than source for some tables, the stats are stale — not a data problem.

**Exit codes:** `0` = all checks passed, `1` = warnings only, `2` = one or more failures, `3` = aborted because a prerequisite or query failed (verification could not complete — the cause is printed, and it is never reported as a pass).

**Requires:** `PGCOPYDB_SOURCE_PGURI`, `PGCOPYDB_TARGET_PGURI`

**Read-only** — connects with `default_transaction_read_only=on`; makes no modifications to either database. No global statement timeout: exact-count `COUNT(*)` queries set their own via `--exact-count-timeout`.

---

#### `preflight-check.sh`

Validates all migration prerequisites before starting `pgcopydb clone --follow`. Checks source, target, and migration instance, reporting PASS/WARN/FAIL for each item.

```bash
~/preflight-check.sh
```

**Checks performed:**
- **Source:** connectivity, `wal_level = logical`, replication permission (REPLICATION, SUPERUSER, or rds_replication), available replication slots, available WAL senders, leftover pgcopydb slot, FOR ALL TABLES publications, `wal_sender_timeout`, `max_slot_wal_keep_size` (PASS on `-1`; WARNs on any finite value, since the slot is invalidated if retained WAL exceeds it during the copy, and when the setting is absent or cannot be read), prepared transactions, per-schema read permissions (USAGE plus SELECT on tables, materialized views, and sequences) scoped to what `~/filters.ini` will migrate — matviews are counted as tables (relkind `'m'`) and called out in the detail line; schemas/tables outside the filter scope are skipped
- **Target:** connectivity, replication permission, leftover pgcopydb schema, extension compatibility (FAILs if any source extension is absent on target — add missing ones to `[exclude-extension]` in `filters.ini` if the exclusion is intentional)
- **Instance:** `~/filters.ini` exists (WARNs if it uses a pgcopydb-disallowed section combination — `include-only-table` with `exclude-schema`/`exclude-table`, or `include-only-schema` with `exclude-schema`), pgcopydb binary on PATH, wal2json numbers (pgoutput or wal2json 2.6+ PASS; older wal2json WARNs when CDC would round nothing in scope and FAILs when it would; missing/disallowed wal2json, or a probe that can't tell the version, FAILs unless `WAL2JSON_NUMERIC_AS_STRING` answers it)

**When to use:** Before every migration attempt. Run after setting up `~/.env` and `~/filters.ini` but before `~/start-migration-screen.sh`. Fix all FAILs before proceeding. Review WARNs — especially `wal_sender_timeout` (should be `0` for large migrations), `max_slot_wal_keep_size` (should be `-1`) and leftover state from previous attempts.

**Requires:** `PGCOPYDB_SOURCE_PGURI`, `PGCOPYDB_TARGET_PGURI`

**Exit code:** 0 if no FAILs, 1 if any FAILs.

**Read-only** — connects with `default_transaction_read_only=on`, a statement timeout, and a lock timeout; makes no modifications to either database.

---

#### `fix-replica-identity.sh`

Finds tables on the source that have default replica identity and no primary key or unique index, then generates `ALTER TABLE ... REPLICA IDENTITY FULL` statements. Previews the statements and prompts before applying.

```bash
~/fix-replica-identity.sh
```

**When to use:** Before starting a migration with `--follow` (CDC). Tables without a primary key and with default replica identity cannot be replicated via logical decoding. This script sets them to FULL so that CDC can track changes by comparing entire rows.

**Requires:** `PGCOPYDB_SOURCE_PGURI`

**Caution:** Runs ALTER TABLE on the **source** database. REPLICA IDENTITY FULL increases WAL volume for UPDATE/DELETE on affected tables. Review the list before confirming.

---

#### `filters.ini`

pgcopydb filter configuration file. Controls which schemas, tables, extensions, and event triggers are excluded from the migration.

```ini
[exclude-schema]
schema_to_skip

[exclude-table]
public.table_to_skip

[exclude-extension]
extension_to_skip

[exclude-event-trigger]
trigger_to_skip
```

**Important rules:**
- No comments allowed inside sections (pgcopydb parses `#` lines as object names)
- All comments must go before the first section
- `include-only` and `exclude` sections are mutually exclusive: pgcopydb rejects `include-only-table` with `exclude-schema`/`exclude-table`, and `include-only-schema` with `exclude-schema`. `preflight-check.sh` WARNs on these combinations
- `[exclude-extension]` uses `pg_depend` to find and exclude all objects owned by the listed extensions, including views and functions in `public`. See [supported extensions](https://planetscale.com/docs/postgres/extensions) for what PlanetScale supports
- After pgcopydb completes STEP 1 (catalog), verify extension filtering worked: `sqlite3 $DIR/schema/filter.db "SELECT COUNT(*) FROM s_depend;"` must be > 0

**When to customize:** Every migration needs a filters.ini. Common exclusions:
- **RDS:** `rds_tools`, `pg_repack` extensions
- **Supabase:** `auth`, `storage`, `supabase_functions`, `cron`, `realtime`, `supabase_migrations`, `net`, `_supabase`, `graphql`, `graphql_public` schemas; `pg_net`, `pg_graphql`, `pg_repack`, `http`, `pg_stat_monitor`, `pgstattuple` extensions; `supabase_functions.hooks` event trigger
- **AlloyDB:** `ai`, `google_ml`, `helpobj`, `perfsnap`, `pgsnap` schemas; `g_stats`, `google_columnar_engine`, `google_db_advisor`, `google_ml_integration` extensions

---

#### `wal2json-probe.sh`

Shared Bash library, **sourced, not executed**, by `preflight-check.sh` (check 18, `wal2json numbers`) and `run-migration.sh` (before the copy, only when `OUTPUT_PLUGIN=wal2json`).

`wal2json_probe <uri>` prints one line `STATUS|KIND|detail` and always returns 0. It creates a temporary logical slot named `pgcopydb_w2j_probe_<pid>_<epoch>` with `wal2json`, peeks one change with `numeric-data-types-as-string`, drops the slot, and checks that none is left behind. Slot creation runs under `statement_timeout` from `WAL2JSON_PROBE_TIMEOUT`: whole seconds, default `60`, a trailing `s` is accepted, `0` turns the timeout off (the probe then waits for the oldest open transaction, however long). The value is checked before any SQL; anything else (`500ms`, `2min`, `-1`, `abc`, above 2147483) gives `FAIL|bad_timeout`. The probe session sets `default_transaction_read_only=off` so it can run under preflight's read-only `PGOPTIONS`.

`wal2json_large_numbers <uri> [schema_clause] [table_clause]` prints `COUNT|schema.table.col|reason` (`0||` when none) or `ERROR|detail`, always returns 0. It is read-only and lists in-scope (filters-lib fragments) columns that CDC rounds through a double: int8/numeric values above 2^53 (exact `min()`/`max()` when the column leads a btree index, parent or partition, `pg_stats` histogram/MCV otherwise; unindexed never-analyzed columns are skipped), and numeric columns, including domains over numeric, with no precision limit or with a precision above 15 and a scale above 0. Partitions are skipped for the type rule, since the parent already lists the column.

`wal2json_numbers_check <uri> [schema_clause] [table_clause]` is the one decision both scripts use. It prints `LEVEL|ACTION|message`, then optional fix lines. `LEVEL` is `PASS`, `WARN` or `FAIL` (preflight maps it directly). `ACTION` is `flag` (add `--wal2json-numeric-as-string`), `noflag` (run without it) or `stop` (`run-migration.sh` exits 1 before the copy). `WAL2JSON_NUMERIC_AS_STRING` must be empty, `yes` or `no`; anything else is `FAIL|stop` before any SQL.

In `run-migration.sh`, the lines for a run that goes ahead are printed once, from the logged block, so they reach the terminal and `migration.log`; lines for a run that stops go to stderr only (no migration directory exists yet). `Publication:` is printed only for pgoutput. The scripts run under `set -u` and must work on bash 4.2 (e.g. CentOS/RHEL 7), where an empty array is unbound: expand arrays that can be empty as `${a[@]+"${a[@]}"}`.

| Probe result | Meaning | unset | `WAL2JSON_NUMERIC_AS_STRING=yes` | `=no` |
| --- | --- | --- | --- | --- |
| (not wal2json) | `OUTPUT_PLUGIN` is pgoutput or anything else | PASS, no probe, `--publication` only | same | same |
| `PASS\|ok` | wal2json 2.6+ | `PASS\|flag` | `PASS\|flag` | `PASS\|flag` |
| `FAIL\|old_version`, nothing CDC would round | wal2json older than 2.6 | `WARN\|noflag` | `FAIL\|stop` (yes contradicts the probe) | `WARN\|noflag` |
| `FAIL\|old_version`, columns CDC would round, or the scan failed | wal2json older than 2.6 | `FAIL\|stop`, names one column | `FAIL\|stop` | `WARN\|noflag`, accepts rounding |
| `FAIL\|not_installed`, `FAIL\|not_allowed`, `FAIL\|bad_timeout` | wal2json missing or disallowed, or a bad `WAL2JSON_PROBE_TIMEOUT` | `FAIL\|stop` | `FAIL\|stop` | `FAIL\|stop` |
| `WARN\|timeout`, `WARN\|slots_full`, `WARN\|no_privilege`, `WARN\|error` | the version is unknown | `FAIL\|stop` (fails closed) | `WARN\|flag` | runs the column scan: `WARN\|noflag` if nothing would round, `FAIL\|stop` if a column would or the scan failed |

Docker scenarios for this table live in `tests/pgcopydb-helpers/` at the repo root, not here, because the templates copy `pgcopydb-helpers/*` onto every migration instance.

A timeout detail names the oldest open transaction the role can see (pid, age, state; no query text), or says none is visible without `pg_read_all_stats`. On a standby it says slot creation waits for the primary's running-transactions snapshot and suggests `SELECT pg_log_standby_snapshot();` on the primary.

Known gap: a slot taken between the free-slot pre-check and the probe's own slot creation gives the "all replication slots are in use" path; that race is handled in code but not tested.

---

#### `filters-lib.sh`

Shared Bash library that parses `~/filters.ini` and turns the active filter into SQL scope fragments. **Sourced, not executed** — it defines functions and has no standalone behavior. `preflight-check.sh` and `verify-migration.sh` both source it (via `source "$SCRIPT_DIR/filters-lib.sh"`), so they interpret the filter identically: preflight scopes its per-schema permission checks to what *will* migrate, and verify scopes its source-vs-target comparison to what *was* migrated.

**Key functions:** `parse_filters_ini <path>` (populates `FILTER_*` arrays from `[exclude-schema]`, `[exclude-table]`, `[include-only-schema]`, `[include-only-table]`, `[exclude-extension]`; `[exclude-event-trigger]` is recognised but needs no scoping, and any other section lands in `FILTER_UNKNOWN_SECTIONS`), `filter_scope_mode` (precedence: `include-only-table` > `include-only-schema` > `exclude-schema` > `all`), `schema_clause <col>` / `table_clause <schema-col> <rel-col>` / `extension_clause <col>` (emit `AND ... IN/NOT IN (...)` fragments for any catalog column), `filter_scope_describe` (header summary), `filter_conflicts` (pgcopydb-disallowed section combinations), and `filter_unknown_sections` (sections the library does not model).

**Dependency-scope functions:** `extension_rel_clause <schema-col> <rel-col>` and `extension_oid_clause <catalog> <oid-col>` (objects owned by an excluded extension — the name-keyed form works against `pg_class`, `information_schema.columns`, `pg_indexes`, `pg_views` and `pg_sequences`; the oid-keyed form covers `pg_proc` and `pg_constraint`), `fk_target_clause <confrelid-col>`, `sequence_owner_clause <schema-col> <rel-col>`, and `view_dep_clause <schema-col> <rel-col>` (recursive, so a view on a view on an excluded table is caught). All are built from one internal out-of-scope predicate, so a new reason for exclusion is added in one place. **Every clause returns the empty string when the filter has nothing to exclude** — that is what keeps an empty filters.ini byte-identical to a filter-unaware comparison.

---

#### Source-Specific: Supabase RLS

Supabase source databases typically have Row-Level Security on application tables. Without `BYPASSRLS`, the migration user reads zero rows from RLS-protected tables and the migration silently produces an incomplete target. Detect and fix on the source:

```sql
-- Find RLS-protected tables (run per schema)
SELECT tablename, rowsecurity
FROM pg_tables
WHERE schemaname = '<schema_name>' AND rowsecurity = true;

-- Fix (requires superuser on source)
ALTER ROLE migration_user BYPASSRLS;
```

**When to flag:** Any migration from Supabase, or any source where `pg_tables.rowsecurity = true` exists in user schemas.

---

### Running a Migration

#### `run-migration.sh`

Starts a full `pgcopydb clone --follow` migration. Creates a new timestamped directory (`~/migration_YYYYMMDD-HHMMSS/`), enables core dumps, and logs all output.

```bash
~/run-migration.sh
```

**Default configuration (all values come from `~/.env`):**
- `TABLE_JOBS=8` — parallel COPY workers, also used for `--split-max-parts`
- `INDEX_JOBS=6` — parallel index creation workers
- `SPLIT_TABLES_LARGER_THAN=50GB` — splits large tables into parts
- `OUTPUT_PLUGIN=pgoutput` — logical decoding plugin for CDC
- `PUBLICATION_NAME=migration_pub` — passed as `--publication`; required, the script exits 1 if it is not set
- `FILTER_FILE=~/filters.ini`

**When to use:** Starting a fresh migration. For a COPY-only test (no CDC), remove the `--follow` and `--plugin` flags.

**Requires:** `PGCOPYDB_SOURCE_PGURI`, `PGCOPYDB_TARGET_PGURI`, the file named by `FILTER_FILE`

---

#### `start-migration-screen.sh`

Wrapper that runs `run-migration.sh` inside a detached `screen` session named "migration". Kills any existing migration screen first.

```bash
~/start-migration-screen.sh
```

**When to use:** Always use this instead of running `run-migration.sh` directly. Screen prevents the migration from dying if your SSH session disconnects.

**Useful commands after starting:**
- `screen -r migration` — attach to watch live output
- `Ctrl-A D` — detach from screen (migration keeps running)
- `~/check-migration-status.sh` — check progress without attaching

#### `emergency-stop.sh`

Immediately terminates a running migration and all of its subprocesses (clone/COPY/index/follow workers). Finds the supervisor PID from `$MIGRATION_DIR/pgcopydb.pid` (with a `pgrep` fallback), prints what will be stopped plus the consequences, and — after a single `[y/N]` confirmation — sends `SIGTERM` to the whole process group, then escalates automatically to repeated `SIGKILL` (process group plus each surviving PID). If anything is still alive after that, it warns loudly with the leftover PIDs and exits non-zero rather than failing silently. Also quits the detached `migration` screen session. Reads the SQLite catalog directly to report copy progress and recommend the right resume path.

```bash
~/emergency-stop.sh
MIGRATION_DIR=~/migration_YYYYMMDD-HHMMSS ~/emergency-stop.sh
```

**When to use:** An emergency — e.g. the source database is overloaded during the initial copy, or the migration must be halted at once.

**Stop-only and resumable:** it does NOT drop the replication slot, snapshot, or target data. The migration dir, SQLite catalog, and source slot are preserved, so afterwards you can resume with `resume-migration.sh` (or `resume-cdc.sh` if the initial COPY had finished). To instead abandon and start over, run `drop-replication-slots.sh` → `target-clean.sh` → `start-migration-screen.sh`. Leaving the slot in place keeps WAL accumulating on the source until you resume or drop it.

**Requires:** a running migration. **No `~/.env` needed** — it never reads DB credentials (and never prints process command lines, which would leak PGURI passwords).

**Exit code:** `0` when processes were stopped or nothing was running; `1` if pgcopydb processes survived (it lists the leftover PIDs).

---

### Monitoring

#### `slack-migration-alerts.sh`

Sends Slack alerts for migration events. Runs from cron (default every 2 min) and fires each alert exactly once. Requires `SLACK_WEBHOOK_URL` in `~/.env`.

```bash
~/slack-migration-alerts.sh --test         # send a test message to verify the webhook
~/slack-migration-alerts.sh --setup        # install cron job (default every 2 min)
~/slack-migration-alerts.sh --setup --interval N  # custom interval (1-59 min)
~/slack-migration-alerts.sh --uninstall    # remove the cron job
```

**Alerts fired:**
- Process stopped unexpectedly (fires once per running→stopped transition)
- New ERROR lines in `migration.log` (fires once per new batch)
- Initial copy completed — data, indexes, constraints, sequences, and post-data done; CDC phase is starting (fires once)
- Migration completed successfully (fires once)
- Migration failed with non-zero exit code (fires once)

All alerts include the PlanetScale branch ID (parsed from `PGCOPYDB_TARGET_PGURI`) and migration progress context (tables, data GB, runtime). Alert messages do not include raw log content.

**State file:** `$MIGRATION_DIR/.notify-state` — resets automatically when a new migration directory is created.

**Webhook:** set `SLACK_WEBHOOK_URL` in `~/.env`

---

#### `check-migration-status.sh`

Displays a full migration progress dashboard: phase completion status, table/index/constraint copy progress, CDC streaming, error counts, runtime, and active database operations on the target.

```bash
~/check-migration-status.sh
```

**Output includes:**
- Phase 1-10 status (catalog, dump, restore, copy, indexes, constraints, vacuum, sequences, post-data)
- Copy task progress with split table tracking
- Data transferred in GB
- pg_restore error counts (within tolerance vs exceeds)
- Active queries on the target (COPY, CREATE INDEX, VACUUM, etc.)

**Requires:** `PGCOPYDB_TARGET_PGURI` (for active operations query). Reads from the most recent `~/migration_*` directory.

**Read-only** — connects with `default_transaction_read_only=on`, a statement timeout, and a lock timeout; makes no modifications.

---

#### `check-copy-progress.sh`

Shows how much data is left for each running COPY task (a whole table, or one part of a split table). Wraps `pgcopydb list progress`, then measures each running task in rows on the **source**.

```bash
~/check-copy-progress.sh
~/check-copy-progress.sh --no-target                                 # skip the target size query
MIGRATION_DIR=~/migration_YYYYMMDD-HHMMSS ~/check-copy-progress.sh   # explicit dir
```

**Sections:**
1. **pgcopydb list progress** — table and index counts from pgcopydb.
2. **Running COPY tasks** — for each task: bytes sent, rows copied (`pg_stat_progress_copy` on the source, or on the target when the source is older than PostgreSQL 14), estimated rows (`EXPLAIN` on the task's `WHERE` clause), percent, rows/s, elapsed time, and ETA.
3. **COPY tasks not started** — tables and split parts with no start time in the `summary` table.
4. **Target size** — `pg_database_size` and the WAL size (`pg_ls_waldir()`, needs `pg_monitor`).

**Why rows, not bytes:** pgcopydb splits integer-keyed tables into equal key ranges, not equal data sizes, and the last part has no upper bound. `s_table_size` is `pg_table_size()`, which includes compressed TOAST, while `summary.bytes` is uncompressed COPY text. On a large table with text columns, one part can send several times the on-disk size of the full table. The `Bytes` row of `pgcopydb list progress` has the same mix, so Done can be larger than Total.

**Interpreting it:** `est_rows` is a planner estimate, so `pct` can pass 100% for a short time before a task finishes. The ETA uses the average row rate since the task started. The script finds the COPY session for each task by its `application_name`, which pgcopydb sets to `pgcopydb[<worker pid>] ...`. A `-` in `copied` means no COPY session for the worker was found on the source or the target. `stopped` means the worker process for the task is not running; if all tasks show `stopped`, pgcopydb is down.

**When to use:** During the COPY phase, when a large table or split part runs for a long time and you need to know how much is left.

**Requires:** `PGCOPYDB_SOURCE_PGURI`, `PGCOPYDB_TARGET_PGURI` (optional with `--no-target`). Reads from the most recent `~/migration_*` directory.

**Read-only** — opens the SQLite catalog with `-readonly` and connects with `default_transaction_read_only=on`, a statement timeout, and a lock timeout. `EXPLAIN` does not run the query.

---

#### `check-copy-stall.sh`

Diagnoses a stalled or slow COPY by inspecting live session, lock, and wait state on the **target** database. Use it when `check-migration-status.sh` shows a COPY that does not seem to be progressing, to determine *why*.

```bash
~/check-copy-stall.sh
~/check-copy-stall.sh --no-sample          # skip the throughput sample
~/check-copy-stall.sh --sample-secs 15     # longer throughput window
```

**Sections:**
1. **Blocking tree** — sessions blocked on a lock and the session holding it (`pg_blocking_pids`). Empty = nothing is lock-blocked.
2. **Ungranted locks** — anything waiting to acquire a lock.
3. **Wait-event summary** — histogram of backends by `wait_event_type`/`wait_event`, to classify the limiter (source feed vs disk IO vs WAL vs lock vs replication).
4. **Active COPY operations** — `pg_stat_progress_copy` with wait state and age, oldest first.
5. **Running vacuums** — `pg_stat_progress_vacuum` with phase and % scanned.
6. **Idle-in-transaction** — parked worker connections that pin the xmin horizon.
7. **Ingest throughput** — WAL written and DB growth sampled over a few seconds (proves data is landing even if one stream looks idle).

**Interpreting it:** The most common cause of an apparent stall is *not* a lock. A COPY backend in `wait_event = ClientRead` is waiting on the source feed (pgcopydb / source / network), not on the target. Autovacuum cannot lock-block a COPY (`ShareUpdateExclusiveLock` vs `RowExclusiveLock` don't conflict) but a full-table vacuum on a table being loaded steals IO/WAL bandwidth and throttles throughput — mitigate with per-table `ALTER TABLE ... SET (autovacuum_enabled = false)` during the load, re-enabled + `ANALYZE` after. pgcopydb cycles parts through a fixed worker pool, so COPY pids appear and disappear normally; judge progress by section 7 and changing row counts, not a single per-pid snapshot.

**When to use:** Whenever a migration looks stalled or unusually slow during the COPY phase. Run it a couple of times to compare.

**Requires:** `PGCOPYDB_TARGET_PGURI`

**Read-only** — connects with `default_transaction_read_only=on`, a statement timeout, and a lock timeout; makes no modifications to the target.

---

#### `check-cdc-status.sh`

Displays CDC-specific replication progress: apply and streaming LSN positions, backlog gap, apply rate, ETA to catch-up, and source replication slot health.

```bash
~/check-cdc-status.sh
```

**Output includes:**
- Apply LSN from `pg_replication_origin_status` on the target, which updates on each applied transaction. Falls back to the sentinel `replay_lsn`, which updates only at SQL file boundaries, and then to the log
- Streaming LSN (from sentinel SQLite DB)
- Apply backlog in GB/MB
- Apply rate (GB/hr) and estimated time to catch up
- Source replication slot flush lag, restart lag, and WAL status
- Process count (confirms pgcopydb is still running)

**When to use:** After the initial COPY completes and CDC is actively streaming. Use this to determine when the migration is caught up and ready for cutover.

**Key indicator:** "CDC IS CAUGHT UP" (gap < 100 MB) means you can proceed with cutover.

**Requires:** `PGCOPYDB_SOURCE_PGURI`, `PGCOPYDB_TARGET_PGURI`

**Read-only** — connects with `default_transaction_read_only=on`, a statement timeout, and a lock timeout; makes no modifications.

---

#### `check-log-errors.sh`

Groups the ERROR and FATAL lines in `migration.log` into categories. For each category, it prints the event count, the first and last timestamp, and the most frequent messages. Quoted names, numbers, LSNs, and WAL segment names are replaced, so one error on many objects shows as one message.

```bash
~/check-log-errors.sh                                  # newest ~/migration_*/migration.log
~/check-log-errors.sh /path/to/migration.log
~/check-log-errors.sh --since "2026-10-29 12:00" --warnings
~/check-log-errors.sh --show "restore: POLICY"         # print the raw lines for matching categories
```

| Flag | Default | Description |
|------|---------|-------------|
| `--since "YYYY-MM-DD HH:MM"` | — | Read only lines at or after this time. `migration.log` is appended by every run and resume |
| `--warnings` | off | Also include WARN lines |
| `--top <n>` | 3 | Messages to show per category |
| `--show <text>` | — | Print every log line for the categories whose name contains `<text>` (case-insensitive) |

**Categories:**
- `restore: <TYPE>` — a pg_restore object failure. The category is the object type (`POLICY`, `FK CONSTRAINT`, `ACL`, `TRIGGER`) and the message is the reason. The script takes the type from the `Command was:` statement after the error. pg_restore prints the `from TOC entry` line only with `--verbose`; when that line is present, the script uses its type. `restore: other` is a pg_restore error with no statement
  - The pg_restore lines in `migration.log` are not clean. pgcopydb reads pg_restore output in 1024-byte chunks and logs each chunk line by line, so a line that crosses a chunk edge is split into two log lines. pg_restore writes `pg_restore:`, `error: `, and the message body as separate writes to unbuffered stderr, so with `--jobs` the prefixes of different workers mix (for example `pg_restore:pg_restore:  error: error: could not execute query: ...`). The script joins the pg_restore lines of each pgcopydb process again and splits them at `could not execute query:`, which starts each message body. Thus `grep -c "pg_restore: error:"` gives a smaller count than the script
  - The header shows the number of failed statements in the log. With `--jobs`, pg_restore counts each failed item two times in `errors ignored on restore` (the worker reports its error count, and the leader adds one more for the item), so that number is about two times the real count
- `slot: missing`, `slot: invalidated / WAL removed`, `slot: in use`, `slot: limit reached`, `slot: other` — replication slot errors on the source. `cannot read from logical replication slot` (SQLSTATE 55000) is an invalidated slot; `--show slot` prints the `DETAIL` line with the cause
- `replication origin`, `cdc: stream`, `cdc: apply / transform` — CDC errors
- `pgcopydb summary` — pgcopydb lines that end in `see above for details`. They repeat an error that is counted in a different category
- `connection`, `timeout / lock`, `resources`, `permission`, `extension`, `data / constraint`, `already exists`, `missing object`, `process exit`, `other`

Categories come from the message text first, then from the SQLSTATE that pgcopydb logs as `[SOURCE pid] [SQLSTATE]`. These lines are not counted as events: continuation lines (`DETAIL`, `HINT`, `Context`, `SQL query`, `Command was` and the SQL text after it), and header lines that end in a colon, such as `Failed to send replication command:`. `--show` prints the continuation lines with their event.

**When to use:** After a failed or noisy run, before you read the full log. It shows if the errors are a large number of one schema object type (for example, policies that reference roles not on the target) or a CDC problem (for example, an invalidated slot).

**Requires:** a readable `migration.log`. Takes the path as an argument, else `$MIGRATION_DIR/migration.log`, else the newest `~/migration_*/migration.log`. **No `~/.env` needed** — it does not connect to a database.

**Exit codes:** `0` = no errors, `1` = errors found, `3` = log not readable.

---

### Recovery

#### `resume-migration.sh`

Resumes a previously interrupted `pgcopydb clone --follow` migration. Backs up the SQLite catalog before resuming.

```bash
~/resume-migration.sh                                                    # uses most recent migration dir
MIGRATION_DIR=~/migration_YYYYMMDD-HHMMSS ~/resume-migration.sh          # specify explicitly
```

**Important:** The script reads `SPLIT_TABLES_LARGER_THAN`, `OUTPUT_PLUGIN` and `PUBLICATION_NAME` from the same `~/.env` as `run-migration.sh`. pgcopydb requires catalog consistency — do not change any of them between the original run and the resume. pgcopydb records the publication name in the slot file but never compares it, so a changed name fails silently by streaming from a different set of tables.

**When to use:** After pgcopydb crashes, the instance reboots, or the migration is interrupted. To start completely over instead, run `~/target-clean.sh` + `~/drop-replication-slots.sh` first, then `~/start-migration-screen.sh`.

**Requires:** `PGCOPYDB_SOURCE_PGURI`, `PGCOPYDB_TARGET_PGURI`, existing migration directory

---

#### `resume-cdc.sh`

Resumes only the CDC phase of a previously interrupted migration using `pgcopydb follow`. Does not re-attempt the clone (schema dump/restore, COPY, index creation).

```bash
~/resume-cdc.sh                                                          # uses most recent migration dir
MIGRATION_DIR=~/migration_YYYYMMDD-HHMMSS ~/resume-cdc.sh                # specify explicitly
```

**When to use:** After the initial COPY completed successfully but CDC was interrupted (crash, reboot, connection drop). If you are unsure whether COPY finished, use `resume-migration.sh` instead — it will resume from wherever pgcopydb left off. Output is written to `migration.log` in the migration directory.

**Requires:** `PGCOPYDB_SOURCE_PGURI`, `PGCOPYDB_TARGET_PGURI`, existing migration directory with completed COPY

---

#### `start-resume-cdc-screen.sh`

Runs `resume-cdc.sh` inside a detached screen session named `resume-cdc`, so CDC survives SSH disconnects.

The script exits 1 and starts nothing in these cases:
- `~/.env` or the migration directory is missing.
- A `pgcopydb clone` or `pgcopydb follow` process is already running. Stop it with `emergency-stop.sh` first.
- The `pgcopydb` replication slot on the source is active.

After the start, the script waits 10 seconds. If `pgcopydb follow` is not running, it prints the end of `migration.log` and exits 1.

```bash
~/start-resume-cdc-screen.sh
MIGRATION_DIR=~/migration_YYYYMMDD-HHMMSS ~/start-resume-cdc-screen.sh   # specify explicitly
screen -r resume-cdc                                                     # attach; Ctrl-A D to detach
```

**When to use:** In place of `resume-cdc.sh` when you resume CDC from an SSH session.

**Requires:** the same as `resume-cdc.sh`

---

#### `target-clean.sh`

Wipes all user objects from the target database for a fresh re-migration. Shows a summary of what will be dropped and prompts for confirmation.

```bash
~/target-clean.sh
```

**What it drops:** All non-default schemas (CASCADE), materialized views, publications, event triggers, standalone custom types. Recreates the `public` schema from scratch. Verifies no stale custom types remain.

**What it preserves:** `pg_catalog`, `information_schema`, `pscale_extensions` (see [Managing Roles](https://planetscale.com/docs/postgres/connecting/roles)), extension-owned objects.

**When to use:** Before retrying a migration from scratch. Always run this before `run-migration.sh` on a second attempt.

**Caution:** This is destructive — it wipes everything on the target. Does NOT use `DROP OWNED BY ... CASCADE` (that approach leaves stale composite types that cause COPY failures).

**Requires:** `PGCOPYDB_TARGET_PGURI`

---

#### `drop-replication-slots.sh`

Cleans up pgcopydb replication artifacts on both source and target databases.

```bash
~/drop-replication-slots.sh              # uses default slot name "pgcopydb"
~/drop-replication-slots.sh my_slot      # custom slot name
```

**What it cleans:**
- **Source:** Drops the logical replication slot (terminates active consumer if needed)
- **Source:** Drops the publication of the same name. pgcopydb creates it only for the `pgoutput` plugin. The drop needs ownership of the publication; the script warns and continues if it fails
- **Target:** Drops the replication origin and the `pgcopydb` sentinel schema

**When to use:** After a migration completes or is abandoned. Replication slots that are not consumed will cause WAL to accumulate on the source until the disk fills up. Always clean up slots when done.

**Requires:** `PGCOPYDB_SOURCE_PGURI`, `PGCOPYDB_TARGET_PGURI`

---

### Cutover

#### `stop-cdc.sh`

Sets the CDC endpoint LSN so pgcopydb stops streaming after reaching a specific position. This is how you initiate cutover. The script fetches the current WAL LSN from the source automatically, displays it, and prompts for confirmation before writing it to the sentinel.

**Replica source:** if `pg_is_in_recovery()` is true on the source, the script uses `pg_last_wal_replay_lsn()` instead. `PGCOPYDB_PRIMARY_PGURI` is then required; without it, the script exits 1. The script exits 1 if the primary is in recovery or if its `system_identifier` differs from the source. It reads `pg_current_wal_flush_lsn()` on the primary and waits until the replica replays up to that LSN. If WAL replay is paused on the replica, the script exits 1.

```bash
~/stop-cdc.sh
MIGRATION_DIR=~/migration_YYYYMMDD-HHMMSS ~/stop-cdc.sh  # explicit dir
```

**Cutover procedure:**
1. Stop writes to the source database (maintenance mode, read-only, etc.)
2. Run `stop-cdc.sh` — it fetches the current WAL LSN, shows it, and asks you to confirm
3. Wait for `check-cdc-status.sh` to show `Apply LSN` has reached the `endpos` LSN confirmed in step 2; once pgcopydb exits, the script prints `*** MIGRATION IS NOT RUNNING ***`
4. pgcopydb exits cleanly
5. Verify data on the target
6. Switch application to the target
7. Run `drop-replication-slots.sh` to clean up

**Requires:** `PGCOPYDB_SOURCE_PGURI`, `PGCOPYDB_TARGET_PGURI`; `PGCOPYDB_PRIMARY_PGURI` when the source is a replica

---

## Troubleshooting with the Migration Log

The migration log (`~/migration_*/migration.log`) is the single most valuable troubleshooting artifact. It contains the full pgcopydb output including:

- **Connection strings** (sanitized) and pgcopydb version at the top
- **STEP-by-step progress** with timestamps for every phase
- **Table split decisions** — which tables were split, how many parts, and why (size, CTID vs integer partitioning)
- **Extension filtering results** — how many extensions matched, how many `pg_depend` entries were found
- **Per-table COPY details** — OID, schema, table name, parts, duration, bytes transferred, index count, and index creation time
- **Error details** — full stack traces, pg_restore errors with the failing SQL, connection failures
- **End-of-run summary table** — wall clock and cumulative duration for each phase (COPY, INDEX, CONSTRAINTS, VACUUM), total data transferred, and concurrency used

Example end-of-run summary:
```
                                               Step   Connection    Duration    Transfer   Concurrency
 --------------------------------------------------   ----------  ----------  ----------  ------------
   Catalog Queries (table ordering, filtering, etc)       source       1s993                         1
                                        Dump Schema       source       224ms                         1
                                     Prepare Schema       target       755ms                         1
      COPY, INDEX, CONSTRAINTS, VACUUM (wall clock)         both      53m52s                        44
                                  COPY (cumulative)         both       1h15m      435 GB            16
                          CREATE INDEX (cumulative)       target       1h27m                        12
                           CONSTRAINTS (cumulative)       target       830ms                        12
                                VACUUM (cumulative)       target      12m39s                        16
                                    Reset Sequences         both        62ms                         1
                                    Finalize Schema         both         48s                        12
 --------------------------------------------------   ----------  ----------  ----------  ------------
                          Total Wall Clock Duration         both      54m42s                        60
```

**Key troubleshooting patterns:**
- Search for `ERROR` to find failures
- Search for `errors ignored on restore:` to see pg_restore error count
- Search for `Splitting` or `split` to see table partitioning decisions
- Search for `s_depend` or `pg_depend` to verify extension filtering
- Check the exit code at the end: `Exit code: 0` means success

When asking for help with a failed migration, share the full log or at minimum the last 100 lines and any ERROR lines.

### pgcopydb SQLite Catalogs

pgcopydb tracks all migration state in SQLite databases inside the migration directory. Several of the monitoring scripts read directly from these catalogs, and they are invaluable for troubleshooting:

- **`schema/source.db`** — The primary tracking database. Contains tables for every object being migrated:
  - `s_table` — all tables with OIDs, sizes, and row estimates
  - `s_table_part` — split table parts (when using `--split-tables-larger-than`)
  - `s_index` — all indexes
  - `s_constraint` — all constraints
  - `summary` — per-object timing: start/done epochs, bytes transferred (used by `check-migration-status.sh`)
  - `vacuum_summary` — vacuum completion tracking
  - `sentinel` — CDC state: `replay_lsn`, `write_lsn`, `endpos` (used by `check-cdc-status.sh` and `stop-cdc.sh`)

- **`schema/filter.db`** — Extension filtering state:
  - `s_depend` — objects matched via `pg_depend` for `[exclude-extension]` filtering. **Must have rows > 0** after STEP 1 or extension-owned objects in `public` won't be filtered.

**Useful queries:**
```bash
# Check which tables are still copying
sqlite3 ~/migration_*/schema/source.db \
  "SELECT s.nspname, s.relname, s.bytes, s.start_time_epoch, s.done_time_epoch
   FROM summary s WHERE s.tableoid IS NOT NULL AND s.done_time_epoch IS NULL;"

# Check the largest tables and their copy times
sqlite3 ~/migration_*/schema/source.db \
  "SELECT nspname, relname, bytes, (done_time_epoch - start_time_epoch) as secs
   FROM summary WHERE tableoid IS NOT NULL AND done_time_epoch IS NOT NULL
   ORDER BY bytes DESC LIMIT 20;"

# Check CDC sentinel state
sqlite3 ~/migration_*/schema/source.db \
  "SELECT * FROM sentinel;"

# Verify extension filtering
sqlite3 ~/migration_*/schema/filter.db \
  "SELECT COUNT(*) FROM s_depend;"
```

---

## Typical Migration Workflow

```
1. PREPARE
   - Set up ~/.env with connection strings
   - Customize ~/filters.ini for your source
   - Run ~/compare-pg-params.sh to review parameter differences
   - Run ~/preflight-check.sh to validate prerequisites (fix FAILs before proceeding)
   - Run ~/fix-replica-identity.sh if using CDC (--follow)

2. MIGRATE
   - Run ~/start-migration-screen.sh to begin
   - Monitor with ~/check-migration-status.sh (initial copy phase)
   - Monitor with ~/check-cdc-status.sh (CDC catch-up phase)
   - Run ~/slack-migration-alerts.sh --setup to enable Slack alerts (optional)

3. CUTOVER (when CDC is caught up)
   - Stop writes to source
   - Run ~/stop-cdc.sh to set the endpoint
   - Wait for pgcopydb to finish applying and exit
   - Verify data on target
   - Switch application to target

4. CLEANUP
   - Run ~/drop-replication-slots.sh to remove replication artifacts

IF SOMETHING GOES WRONG:
   - Run ~/resume-migration.sh to resume after a crash (full clone + CDC)
   - Run ~/resume-cdc.sh to resume only CDC (when COPY already completed)
   - Run ~/target-clean.sh + ~/drop-replication-slots.sh to start over
```

## Configuration

Every tunable is set once in `~/.env` and picked up by every script that uses it. No script hardcodes these values. See [Cluster configuration parameters](https://planetscale.com/docs/postgres/cluster-configuration/parameters) for understanding target-side capacity when tuning them:

| Variable | Default | pgcopydb option | Used in |
|----------|---------|-----------------|---------|
| `PGCOPYDB_SOURCE_PGURI` | none (required) | `--source` | all scripts |
| `PGCOPYDB_TARGET_PGURI` | none (required) | `--target` | all scripts |
| `PGCOPYDB_PRIMARY_PGURI` | unset | — | stop-cdc.sh (required for a replica source) |
| `TABLE_JOBS` | 8 | `--table-jobs`, `--split-max-parts` | run-migration.sh, resume-migration.sh, resume-cdc.sh |
| `INDEX_JOBS` | 6 | `--index-jobs` | run-migration.sh, resume-migration.sh |
| `SPLIT_TABLES_LARGER_THAN` | 50GB | `--split-tables-larger-than` | run-migration.sh, resume-migration.sh, resume-cdc.sh |
| `OUTPUT_PLUGIN` | pgoutput | `--plugin` | run-migration.sh, resume-migration.sh, resume-cdc.sh |
| `PUBLICATION_NAME` | `migration_pub` | `--publication` | run-migration.sh, resume-migration.sh, resume-cdc.sh |
| `WAL2JSON_PROBE_TIMEOUT` | 60 (seconds) | — | preflight-check.sh, run-migration.sh (wal2json only) |
| `WAL2JSON_NUMERIC_AS_STRING` | unset | `--wal2json-numeric-as-string` | preflight-check.sh, run-migration.sh (wal2json only) |
| `FILTER_FILE` | `~/filters.ini` | `--filter` | run-migration.sh, resume-migration.sh, resume-cdc.sh, preflight-check.sh, verify-migration.sh |
| `SLACK_WEBHOOK_URL` | unset | — | slack-migration-alerts.sh |

### `OUTPUT_PLUGIN`

`pgoutput` is the default. It is part of PostgreSQL core, so the source server needs no extension. pgcopydb builds a publication from the table list in `FILTER_FILE` and drops it during `pgcopydb stream cleanup`. Compared to `wal2json` it sends about 4.5x less network volume and uses about 4x less CPU on the source.

`wal2json` and `test_decoding` remain supported. Set `OUTPUT_PLUGIN=wal2json` to use the previous plugin; the source server must have the `wal2json` extension installed.

With `wal2json`, `run-migration.sh` adds `--wal2json-numeric-as-string` only when the source wal2json is 2.6+, or when `WAL2JSON_NUMERIC_AS_STRING=yes` answers a probe that could not tell. Without it, bigints above 2^53 and numerics wider than 15 digits are rounded during CDC (pgcopydb parses JSON numbers as doubles), while the snapshot copy stays exact. The setting is fixed when the run starts (`replication_slot.wal2json_numeric_as_string` in `schema/source.db` on newer pgcopydb, line 5 of `cdc/slot` on 0.20.0); the resume scripts read it there and WARN if it is off or unreadable; a resume ignores the flag, so a run started without it needs a fresh start. Older wal2json WARNs and runs without the flag when CDC would round nothing in scope, and stops when it would (values above 2^53, or numeric wider than 15 digits) unless `WAL2JSON_NUMERIC_AS_STRING=no`. If the probe can't tell the version, the run stops unless `WAL2JSON_NUMERIC_AS_STRING=yes`, or `=no` and the column scan finds nothing CDC would round. See `wal2json-probe.sh`.

`OUTPUT_PLUGIN` and `SPLIT_TABLES_LARGER_THAN` must not change between a run and its resume. pgcopydb requires catalog consistency.

## Critical Warnings

- **Do not use `pgcopydb --restart`** — it wipes the CDC directory and SQLite catalogs without cleaning the target database or correcting previous failures. To start over, use `~/target-clean.sh` + `~/drop-replication-slots.sh` + `~/start-migration-screen.sh` instead.
- **Always clean up replication slots** after a migration — unconsumed slots cause WAL accumulation on the source.
- **Verify extension filtering after STEP 1** — check `SELECT COUNT(*) FROM s_depend;` in `filter.db`. If it's 0, extension-owned objects in `public` won't be filtered.
- **pg_restore error tolerance** — pgcopydb allows up to 10 restore errors by default. If your migration has more, you may need a custom build with a higher `MAX_TOLERATED_RESTORE_ERRORS`.
