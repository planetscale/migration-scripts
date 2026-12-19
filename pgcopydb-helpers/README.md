# PlanetScale Migration Helper Scripts

Migration toolkit for [pgcopydb](https://github.com/planetscale/pgcopydb) — used to migrate PostgreSQL databases to PlanetScale. These scripts run on a migration instance (EC2 or GCP Compute) that has network access to both the source PostgreSQL database and the PlanetScale target.

## Prerequisites

### Source Database

**Permissions:** The migration user needs access to all schemas and tables being migrated. For CDC migrations (`--follow`), it also needs the `REPLICATION` attribute. If you are using a dedicated migration user rather than the database owner, grant the following:

```sql
-- Create the migration user
CREATE ROLE migration_user WITH LOGIN PASSWORD 'your-strong-password' REPLICATION;

-- Connect and schema access
GRANT CONNECT ON DATABASE mydb TO migration_user;
GRANT USAGE ON SCHEMA public TO migration_user;

-- Read access to all tables and sequences
GRANT SELECT ON ALL TABLES IN SCHEMA public TO migration_user;
GRANT SELECT ON ALL SEQUENCES IN SCHEMA public TO migration_user;

-- For future tables created before migration starts
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO migration_user;

-- Prevent idle replication connection from being dropped during long COPY phases
ALTER ROLE migration_user SET wal_sender_timeout = 0;
```

Repeat the `GRANT USAGE`, `GRANT SELECT`, and `ALTER DEFAULT PRIVILEGES` statements for each schema being migrated.

**`wal_sender_timeout`:** Setting this to `0` on the source prevents the replication slot from being dropped during long COPY phases. The initial data copy can take hours on large databases, and the default timeout (60s) may cause PostgreSQL to drop the idle replication connection before CDC streaming begins.

**`max_slot_wal_keep_size`:** The slot retains all WAL from the start of the copy until CDC applies it, and CDC can only apply once the copy finishes. If retained WAL exceeds this limit, PostgreSQL invalidates the slot and the migration must start over. Set it to `-1` (unlimited) for the migration and monitor source disk space. 

**`pgoutput` publication (CDC only):** with the default `OUTPUT_PLUGIN=pgoutput`, the source only streams changes for tables that belong to a publication. Left to itself pgcopydb runs `CREATE PUBLICATION ... FOR TABLE`, which needs `CREATE` on the database **and ownership of every published table** — privileges a read-only `migration_user` does not have and hosted platforms rarely grant. Create the publication once as your platform's admin role instead and point the scripts at it; `migration_user` needs no additional grants.

As the admin role, generate the statement from the catalog. This reproduces the list pgcopydb would build, so **apply the same exclusions as your `~/filters.ini`** — a table in the publication but outside the migration still has its `UPDATE`/`DELETE` blocked, and a migrated table missing from the publication has its changes silently dropped:

```sql
SELECT format('CREATE PUBLICATION migration_pub FOR TABLE %s;',
              string_agg(format('%I.%I', n.nspname, c.relname), ', '
                         ORDER BY n.nspname, c.relname))
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p')
  AND c.relpersistence = 'p'
  AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'pgcopydb')
  AND n.nspname NOT LIKE 'pg_toast%'
  AND n.nspname NOT LIKE 'pg_temp%';
  -- mirror ~/filters.ini, e.g.: AND n.nspname NOT IN ('auth', 'storage', 'realtime')
```

Run the statement it returns. If it fails with `must be owner of table ...`, the admin role does not own some of those tables. Find the owning roles, grant the admin role membership in them, and retry:

```sql
-- Roles owning tables the current role cannot publish
SELECT DISTINCT r.rolname AS owner_role
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_roles r ON r.oid = c.relowner
WHERE c.relkind IN ('r', 'p')
  AND c.relpersistence = 'p'
  AND n.nspname NOT LIKE 'pg_%'
  AND n.nspname != 'information_schema'
  AND NOT pg_has_role(current_user, c.relowner, 'USAGE');
```

```sql
GRANT <owner_role> TO CURRENT_USER;
```

`migration_pub` is the default name in `env`, and `run-migration.sh`, `resume-migration.sh` and `resume-cdc.sh` pass it as `--publication`.
If the publication does not exist when the migration starts, pgcopydb stops immediately with a message naming both options:

```
ERROR  Publication "migration_pub" does not exist on the source database
INFO   Create the publication first, or omit --publication to let pgcopydb create and drop one
```

**`fix-replica-identity.sh` permissions:** The script runs `ALTER TABLE ... REPLICA IDENTITY FULL` on the source, which requires table ownership — `SELECT` alone is not sufficient. Grant `migration_user` membership in the role(s) that own the tables so it inherits ownership privileges. First, find which owner roles are involved:

```sql
-- Find roles that own tables without a primary key or unique index
SELECT DISTINCT r.rolname AS owner_role
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_roles r ON r.oid = c.relowner
WHERE c.relkind = 'r'
  AND c.relreplident = 'd'
  AND n.nspname NOT LIKE 'pg_%'
  AND n.nspname != 'information_schema'
  AND NOT EXISTS (
    SELECT 1 FROM pg_constraint con
    WHERE con.conrelid = c.oid
      AND con.contype IN ('p', 'u')
  );
```

Then grant membership for each `owner_role` returned:

```sql
GRANT <owner_role> TO migration_user;
```

After running `fix-replica-identity.sh`, revoke the membership:

```sql
REVOKE <owner_role> FROM migration_user;
```

**Row-Level Security (RLS) — Supabase and other RLS-heavy sources:** If any source tables have RLS enabled, `migration_user` must bypass it — otherwise pgcopydb sees zero rows for those tables and the target ends up incomplete with no error. Check which tables use RLS (run per schema):

```sql
SELECT tablename, rowsecurity
FROM pg_tables
WHERE schemaname = '<schema_name>'
  AND rowsecurity = true;
```

If any tables are returned, grant the bypass on the source (requires superuser):

```sql
ALTER ROLE migration_user BYPASSRLS;
```

**Logical replication (CDC only):** Logical replication must be enabled on the source before starting a `--follow` migration. How to enable it depends on your platform:

- **Amazon RDS / Aurora:** Set `rds.logical_replication = 1` in the [parameter group](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_WorkingWithParamGroups.html) and reboot the instance. If you are using a custom parameter group, make sure it is associated with your instance. This change requires a reboot — it cannot be applied dynamically.

- **Google Cloud SQL:** Set the `cloudsql.logical_decoding` database flag to `on`. This requires an instance restart. You can set the flag via the [Cloud Console](https://docs.cloud.google.com/sql/docs/postgres/replication/configure-logical-replication), `gcloud`, or Terraform. If you are also using the pglogical extension, you must additionally set `cloudsql.enable_pglogical` to `on`.

- **Google AlloyDB:** Set the `alloydb.logical_decoding = on` database flag and restart the instance. See the [AlloyDB documentation](https://cloud.google.com/alloydb/docs/reference/database-flags) for details on setting database flags.

- **Supabase:** Logical replication is [enabled by default](https://supabase.com/docs/guides/database/replication) — `wal_level` is already set to `logical` and no configuration changes are needed. However, pgcopydb requires a **direct connection** (not a pooled connection). In your Supabase dashboard, go to Project Settings > Database to get the direct connection string. If your migration instance is outside Supabase's network, you will need to enable the [IPv4 add-on](https://supabase.com/docs/guides/platform/ipv4-address) to get a direct-connection-compatible hostname.

- **Self-hosted PostgreSQL:** Set `wal_level = logical` in `postgresql.conf` and restart PostgreSQL. Alternatively, use `ALTER SYSTEM SET wal_level = logical;` followed by a restart.

You can verify logical replication is enabled on any platform with:

```sql
SHOW wal_level;  -- should return 'logical'
```

### Target Database (PlanetScale)

- The target database must be created before starting the migration — pgcopydb does not create databases.
- The PlanetScale Default user has all necessary permissions built in. No additional grants are required. See [Managing Roles](https://planetscale.com/docs/postgres/connecting/roles) for details on users and roles.
- After the migration, you can tune target database settings from the PlanetScale dashboard. See [Cluster configuration parameters](https://planetscale.com/docs/postgres/cluster-configuration/parameters) for available options.
- Review the list of [supported extensions](https://planetscale.com/docs/postgres/extensions) to verify your source extensions are available on PlanetScale before migrating.

### Migration Instance

- Network access to both the source and target databases (typically deployed in the same VPC or peered network as the source).
- pgcopydb installed — built from the [PlanetScale fork](https://github.com/planetscale/pgcopydb).
- `screen` installed for running migrations in detached sessions.
- `sqlite3` installed for the monitoring scripts that read pgcopydb's internal catalogs.

## Setup

1. **Deploy these scripts** to the migration instance home directory (`~/`).

2. **Create `~/.env` from `~/env-template`** and edit the values:

   ```bash
   cp ~/env-template ~/.env
   chmod 600 ~/.env
   ```

   `env-template` holds every setting the scripts read. Only the two connection
   strings are required. The remaining settings have working defaults:

   ```bash
   export PGCOPYDB_SOURCE_PGURI='postgresql://user:pass@source-host:5432/dbname'
   export PGCOPYDB_TARGET_PGURI='postgresql://user:pass@target-host:5432/dbname'

   export TABLE_JOBS=8                       # parallel COPY workers
   export INDEX_JOBS=6                       # parallel index build workers
   export SPLIT_TABLES_LARGER_THAN=50GB      # copy larger tables in parts
   export OUTPUT_PLUGIN=pgoutput             # logical decoding plugin for CDC
   export FILTER_FILE=~/filters.ini          # pgcopydb filter file

   #export SLACK_WEBHOOK_URL='https://hooks.slack.com/services/...'  # optional
   ```

   See [Script Configuration](#script-configuration) for how to tune each value.

   The provisioning templates do not create `~/.env` for you. Every script stops
   with this message until you create it:

   ```
   ERROR: ~/.env not found. Create it from the template:
     cp ~/env-template ~/.env && chmod 600 ~/.env
   ```

3. **Customize `~/filters.ini`** to exclude schemas, tables, and extensions that should not be migrated. See [Filter Configuration](#filter-configuration) below.

4. **Make scripts executable:**

   ```bash
   chmod +x ~/*.sh
   ```

## Migration Workflow

### 1. Prepare

Before starting the migration, compare PostgreSQL parameters between source and target to identify differences that could affect performance. You can review and adjust target parameters in the PlanetScale dashboard — see [Cluster configuration parameters](https://planetscale.com/docs/postgres/cluster-configuration/parameters) for the full list of tunable settings. Note that many of the parameters on a PlanetScale cluster are already tuned appropriately and that copying directly from another provider may not bring benefit.

```bash
~/compare-pg-params.sh
```

Run the preflight check to validate that both databases and the migration instance are ready. This checks connectivity, WAL level, replication permissions, available slots/senders, conflicting publications, per-schema read permissions on objects that `~/filters.ini` will actually migrate (schemas and tables outside that scope are skipped), extension compatibility (source extensions present on target), and local prerequisites:

```bash
~/preflight-check.sh
```

Fix any FAILs before proceeding. Warnings should be reviewed — particularly `wal_sender_timeout` (set to `0` for large migrations), `max_slot_wal_keep_size` (set to `-1` so the slot cannot be invalidated mid-copy), and leftover pgcopydb state from previous attempts.

If you are running a live migration with CDC (`--follow`), fix replica identity on tables that lack a primary key:

```bash
~/fix-replica-identity.sh
```

This finds tables with default replica identity and no unique index, then sets them to `REPLICA IDENTITY FULL` on the source. You will be prompted to review and confirm before any changes are applied.

### 2. Migrate

Start the migration inside a screen session so it survives SSH disconnects:

```bash
~/start-migration-screen.sh
```

This runs `run-migration.sh` in a detached screen. To watch the live output:

```bash
screen -r migration     # attach
# Ctrl-A D              # detach (migration keeps running)
```

### 3. Monitor

Check overall migration progress (copy, indexes, constraints, vacuum) and see active operations (COPY, CREATE INDEX, VACUUM, ALTER TABLE) running on the target with their durations:

```bash
~/check-migration-status.sh
```

To see how much data is left for each running COPY task, in rows copied against the planner's row estimate on the source:

```bash
~/check-copy-progress.sh
```

Use rows, not bytes, to judge a large table. Split parts are equal key ranges, not equal data sizes, and COPY text is uncompressed while `pg_table_size()` includes compressed TOAST.

If a COPY looks stalled or unusually slow during the initial copy, diagnose why on the target — blocking locks, wait events, competing vacuums, and whether data is still landing:

```bash
~/check-copy-stall.sh
```

It is read-only and reports whether anything is actually lock-blocked (usually nothing is — a COPY waiting in `ClientRead` is waiting on the source feed, not the target) and whether autovacuum is throttling throughput.

Once the initial copy completes and CDC is streaming, check replication progress:

```bash
~/check-cdc-status.sh
```

When `check-cdc-status.sh` reports **"CDC IS CAUGHT UP"** (apply backlog < 100 MB), you are ready for cutover.

To receive Slack alerts for migration events (errors, initial copy completion, success/failure), set up the monitor separately. Requires `SLACK_WEBHOOK_URL` in `~/.env`:

```bash
~/slack-migration-alerts.sh --test    # verify webhook before installing
~/slack-migration-alerts.sh --setup   # install cron job (default every 2 min)
```

### 4. Cut Over

1. **Stop writes** to the source database (maintenance mode, read-only, connection drain, etc.).

2. **Set the CDC endpoint** — the script fetches the current WAL LSN from the source, displays it, and asks for confirmation before applying:

   ```bash
   ~/stop-cdc.sh
   MIGRATION_DIR=~/migration_YYYYMMDD-HHMMSS ~/stop-cdc.sh  # explicit dir
   ```

   If the source is a replica, you must set `PGCOPYDB_PRIMARY_PGURI` in `~/.env` to the primary of the source. The script makes sure that the primary is not in recovery and has the same `system_identifier` as the replica. It then waits until the replica replays up to the primary flush LSN, and uses the replica replay LSN as the endpos. If WAL replay is paused on the replica, the script stops with an error.

4. **Wait** for pgcopydb to apply all remaining changes and exit. Monitor with `check-cdc-status.sh`.

5. **Verify** data on the target using `verify-migration.sh`.

   ```bash
   ~/verify-migration.sh
   ```

   The script reads `~/filters.ini` and scopes its checks to the objects the migration actually copied, so schemas, tables, and extensions you excluded (for example Supabase's `auth`, `storage`, and `realtime` schemas) are not reported as missing. A `filters.ini` is required — verify must use the same scope the migration ran with — so the script errors out if one is not found; pass `--filters <path>` to use a file in a non-default location.

6. **Switch** your application to the PlanetScale target.

### 5. Clean Up

After the migration is complete (or abandoned), clean up replication artifacts:

```bash
~/drop-replication-slots.sh              # uses default slot name "pgcopydb"
~/drop-replication-slots.sh my_slot      # custom slot name
```

This drops the replication slot on the source, the replication origin on the target, and the pgcopydb sentinel schema. It also drops the publication that pgcopydb creates on the source for the `pgoutput` plugin, which carries the same name as the slot. **Always do this** — unconsumed replication slots cause WAL to accumulate on the source until the disk fills up.

## Recovery

To halt a running migration immediately — for example when the source database is overloaded during the initial copy — use the emergency stop:

```bash
~/emergency-stop.sh                                                          # uses most recent migration dir
MIGRATION_DIR=~/migration_YYYYMMDD-HHMMSS ~/emergency-stop.sh                # or specify explicitly
```

This terminates `pgcopydb` and all of its workers at once (SIGTERM, escalating to SIGKILL on its own if needed) after prompting for confirmation and printing the consequences. It is **stop-only**: it does not drop the replication slot or touch the target, so the migration stays resumable with `resume-migration.sh` / `resume-cdc.sh` below.

If pgcopydb crashes, the instance reboots, or the migration is interrupted:

```bash
~/resume-migration.sh                                                        # uses most recent migration dir
MIGRATION_DIR=~/migration_YYYYMMDD-HHMMSS ~/resume-migration.sh              # or specify explicitly
```

This backs up the SQLite catalog before resuming and uses `--not-consistent` to allow resuming from a mid-transaction state. The script reads `SPLIT_TABLES_LARGER_THAN` and `OUTPUT_PLUGIN` from the same `~/.env` as `run-migration.sh` — pgcopydb requires catalog consistency, so do not change these values between the original run and the resume.

If the initial COPY completed successfully but CDC was interrupted, you can resume only the CDC phase without re-attempting the clone:

```bash
~/resume-cdc.sh                                                              # uses most recent migration dir
MIGRATION_DIR=~/migration_YYYYMMDD-HHMMSS ~/resume-cdc.sh                    # or specify explicitly
```

This runs `pgcopydb follow` directly (not `clone --follow`), skipping schema dump/restore, COPY, and index creation entirely. Use this when you know the data copy is complete and only CDC streaming needs to restart. Output is written to `migration.log` in the migration directory.

To run the CDC resume in a detached screen session that survives SSH disconnects, use `~/start-resume-cdc-screen.sh`. Attach with `screen -r resume-cdc`. The script does not start if pgcopydb is already running or the replication slot is in use. It exits 1 if `pgcopydb follow` is not running 10 seconds after the start.

To start completely over, wipe the target and clean up replication:

```bash
~/target-clean.sh
~/drop-replication-slots.sh
~/start-migration-screen.sh
```

## Filter Configuration

Every migration needs a filter file to exclude objects that should not be copied. The scripts read the path from `FILTER_FILE` in `~/.env`, which defaults to `~/filters.ini`. Use the filter to exclude source-specific schemas, tables, and extensions that are not needed on the target — particularly extensions not [supported by PlanetScale](https://planetscale.com/docs/postgres/extensions). The file uses pgcopydb's [filter syntax](https://github.com/planetscale/pgcopydb/blob/main/docs/ref/pgcopydb_filter.rst):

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

**Available sections:** `[exclude-schema]`, `[exclude-table]`, `[exclude-extension]`, `[exclude-event-trigger]`, `[include-only-schema]`, `[include-only-table]`. The `include-only` sections are mutually exclusive with the `exclude` sections — pgcopydb rejects `include-only-table` combined with `exclude-schema`/`exclude-table`, and `include-only-schema` combined with `exclude-schema`. `preflight-check.sh` emits a `[WARN]` if it detects one of these combinations.

**Important:** No comments are allowed inside sections — pgcopydb parses `#` lines as object names. Place all comments before the first section.

**Shared parser:** `preflight-check.sh` and `verify-migration.sh` both interpret `~/filters.ini` through `filters-lib.sh`, a sourced helper library (not a standalone script). Keeping the parsing and scope logic in one place ensures both scripts honor the filter identically — preflight scopes its permission checks to what will be migrated, and verify scopes its comparison to what was migrated.

### Common Exclusions by Source

**Amazon RDS:**

```ini
[exclude-extension]
rds_tools
pg_repack
```

**Supabase:**

```ini
[exclude-schema]
auth
supabase_functions
storage
cron
realtime
supabase_migrations
net
_supabase
graphql
graphql_public

[exclude-extension]
pg_net
pg_graphql
pg_repack
http
pg_stat_monitor
pgstattuple

[exclude-event-trigger]
supabase_functions.hooks
```

**Google AlloyDB:**

```ini
[exclude-schema]
ai
google_ml
helpobj
perfsnap
pgsnap

[exclude-extension]
g_stats
google_columnar_engine
google_db_advisor
google_ml_integration
```

## Script Configuration

Every tunable setting lives in `~/.env`. Change a value once and all scripts use it. `env-template` in this directory is the reference copy.

| Variable | Default | pgcopydb option | Description |
|----------|---------|-----------------|-------------|
| `PGCOPYDB_SOURCE_PGURI` | none (required) | `--source` | Source connection string |
| `PGCOPYDB_TARGET_PGURI` | none (required) | `--target` | Target connection string |
| `PGCOPYDB_PRIMARY_PGURI` | unset | — | Primary of the source. Required when the source is a replica. `stop-cdc.sh` waits for the replica to catch up to it |
| `TABLE_JOBS` | 8 | `--table-jobs`, `--split-max-parts` | Parallel COPY workers |
| `INDEX_JOBS` | 6 | `--index-jobs` | Parallel index build workers |
| `SPLIT_TABLES_LARGER_THAN` | 50GB | `--split-tables-larger-than` | Size above which a table is copied in parts |
| `OUTPUT_PLUGIN` | pgoutput | `--plugin` | Logical decoding plugin for CDC |
| `WAL2JSON_PROBE_TIMEOUT` | 60 (seconds) | — | wal2json only: how long the version probe waits for open transactions |
| `WAL2JSON_NUMERIC_AS_STRING` | unset | `--wal2json-numeric-as-string` | wal2json only: `yes` or `no` when the probe can't tell the wal2json version; with an unknown version `no` still stops if an in-scope column would round, on old wal2json it accepts rounding |
| `FILTER_FILE` | `~/filters.ini` | `--filter` | pgcopydb filter file |
| `SLACK_WEBHOOK_URL` | unset | — | Webhook for `slack-migration-alerts.sh` |

Adjust `TABLE_JOBS` and `INDEX_JOBS` based on your instance size and database characteristics. More jobs require more CPU cores and memory. A good baseline for `TABLE_JOBS` is fewer than the vCPU count of whichever is smaller — the SOURCE or TARGET. `INDEX_JOBS` should be fewer than the vCPUs on the TARGET. Exceeding these numbers can overwhelm the SOURCE during the COPY phase or the TARGET during index rebuilding. See [Cluster configuration parameters](https://planetscale.com/docs/postgres/cluster-configuration/parameters) for understanding target-side capacity.

`SPLIT_TABLES_LARGER_THAN` must not change between a run and its resume. pgcopydb requires catalog consistency, so `resume-migration.sh` and `resume-cdc.sh` must use the same value as the original `run-migration.sh`. Set 0 to disable splitting.

### Output plugin

`OUTPUT_PLUGIN` selects the logical decoding plugin that pgcopydb uses for CDC. The default is `pgoutput`:

- `pgoutput` is part of PostgreSQL core, so the source server needs no extension.
- On a mixed INSERT/UPDATE/DELETE workload it sends about 4.5x less network volume and uses about 4x less CPU on the source than `wal2json`.
- pgcopydb builds a publication from the table list in `FILTER_FILE`, so the source server does the filtering. `pgcopydb stream cleanup` drops that publication.

Set `OUTPUT_PLUGIN=wal2json` to use the previous plugin. `wal2json` and `test_decoding` remain supported, but `wal2json` must be installed on the source server.

With `wal2json`, pgcopydb parses each number in the change stream into a double. Values above 2^53 (snowflake ids, for example) and numerics with more than 15 significant digits are rounded during CDC, unless wal2json 2.6+ is asked for `numeric-data-types-as-string`. The snapshot copy is exact, so the damage only shows in rows replayed after it.

`preflight-check.sh` check 18 (`wal2json numbers`) and `run-migration.sh` make the same decision through `wal2json_numbers_check` in `wal2json-probe.sh`. The probe creates a temporary logical slot, peeks one change with `numeric-data-types-as-string`, and drops the slot, because wal2json reports no version to SQL. On wal2json older than 2.6, a read-only scan lists the in-scope columns CDC would round: int8/numeric values above 2^53 (exact `min()`/`max()` on columns that lead a btree index, `pg_stats` for the rest), and numeric columns with no precision limit, or with a precision above 15 and a fractional scale.

| Source | Check 18 | `run-migration.sh` |
|---|---|---|
| `pgoutput` | PASS, no probe | `--publication`, no flag |
| wal2json 2.6+ | PASS | adds `--wal2json-numeric-as-string` |
| wal2json < 2.6, nothing CDC would round | WARN | runs without the flag |
| wal2json < 2.6, columns CDC would round | FAIL, names one | stops before the copy |
| wal2json missing or not in `output_plugin_libraries` | FAIL | stops before the copy |
| the probe can't tell (timeout, no free slot, no privilege, other error) | FAIL | stops before the copy |

`WAL2JSON_NUMERIC_AS_STRING` is the operator's answer when the probe has none. `yes` says the source runs wal2json 2.6+, so the flag is added; if that is wrong, CDC stops at the first `START_REPLICATION` after the copy instead of rounding silently. `no` starts without the flag: on old wal2json it accepts rounding; when the version is unknown it first runs the column scan and still stops if a column would round or the scan fails. Both turn the stop into a WARN that is written to `migration.log`. Neither overrides a missing or disallowed wal2json, and `yes` is refused when the probe shows wal2json older than 2.6.

`WAL2JSON_PROBE_TIMEOUT` bounds the probe's slot creation, which waits for open transactions: whole seconds, default 60 (`60s` also works), `0` for no timeout. Any other value is a FAIL before any SQL runs. A timeout names the oldest open transaction the role can see; without `pg_read_all_stats`, other roles' sessions are hidden. On a standby, slot creation waits for the primary to log a running-transactions snapshot, so the message suggests `SELECT pg_log_standby_snapshot();` on the primary.

pgcopydb stores the numeric setting when a run starts (the `replication_slot` catalog table in `schema/source.db` on newer pgcopydb, line 5 of `cdc/slot` on 0.20.0), so a resume cannot add it. The resume scripts warn when a wal2json run started without the flag.

Do not change `OUTPUT_PLUGIN` in the middle of a migration. A resume must use the same plugin as the original run.

## Troubleshooting

The migration log at `~/migration_*/migration.log` is the most valuable troubleshooting resource. It contains the full pgcopydb output including connection info, step-by-step progress with timestamps, table split decisions, extension filtering results, per-table COPY statistics, and full error details.

Every completed migration ends with a summary table showing wall clock and cumulative duration for each phase, total data transferred, and concurrency:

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

To get a summary of the errors by category, run `check-log-errors.sh`. It groups the ERROR and FATAL lines into categories, for example `restore: POLICY`, `slot: missing`, and `connection`. For each category, it shows the count, the first and last time, and the most frequent messages. Quoted names and numbers are replaced, so the same error on many objects shows as one message:

```bash
~/check-log-errors.sh                        # newest ~/migration_*/migration.log
~/check-log-errors.sh --since "2026-10-29 12:00"
~/check-log-errors.sh --show "restore: POLICY"   # print the log lines for one category
```

`migration.log` keeps the output of all runs and resumes. Use `--since` to read only the most recent run.

**Useful searches in the log:**

- `grep ERROR migration.log` — find failures
- `grep "errors ignored on restore" migration.log` — pg_restore error count
- `grep -i split migration.log` — table partitioning decisions
- `grep s_depend migration.log` — extension filtering verification
- Check the last line for `Exit code: 0` (success) or non-zero (failure)

### SQLite Catalogs

pgcopydb tracks all migration state in SQLite databases inside the migration directory. Several of the monitoring scripts (`check-migration-status.sh`, `check-cdc-status.sh`, `stop-cdc.sh`) read directly from these catalogs.

- **`schema/source.db`** — Primary tracking database with per-table timing, bytes transferred, index/constraint progress, and CDC sentinel state (`replay_lsn`, `write_lsn`, `endpos`).
- **`schema/filter.db`** — Extension filtering state. The `s_depend` table must have rows after STEP 1 or extension-owned objects won't be filtered.

```bash
# Which tables are still copying?
sqlite3 ~/migration_*/schema/source.db \
  "SELECT nspname, relname, bytes FROM summary
   WHERE tableoid IS NOT NULL AND done_time_epoch IS NULL;"

# Largest tables and how long they took
sqlite3 ~/migration_*/schema/source.db \
  "SELECT nspname, relname, bytes, (done_time_epoch - start_time_epoch) as secs
   FROM summary WHERE tableoid IS NOT NULL AND done_time_epoch IS NOT NULL
   ORDER BY bytes DESC LIMIT 20;"

# CDC sentinel state (apply position, streaming position, endpos)
sqlite3 ~/migration_*/schema/source.db "SELECT * FROM sentinel;"

# Verify extension filtering worked
sqlite3 ~/migration_*/schema/filter.db "SELECT COUNT(*) FROM s_depend;"
```

## Script Reference

| Script | Phase | Description |
|--------|-------|-------------|
| `env-template` | Prepare | Reference `~/.env`. Copy to `~/.env` and edit before you start |
| `compare-pg-params.sh` | Prepare | Compare PostgreSQL parameters between source and target |
| `preflight-check.sh` | Prepare | Validate migration prerequisites (connectivity, WAL level, permissions, slots, extension compatibility) |
| `fix-replica-identity.sh` | Prepare | Set REPLICA IDENTITY FULL on tables without primary keys |
| `filters.ini` | Prepare | pgcopydb filter configuration |
| `filters-lib.sh` | Prepare | Shared `filters.ini` parser sourced by `preflight-check.sh` and `verify-migration.sh` (not run directly) |
| `wal2json-probe.sh` | Prepare | Shared wal2json decision (2.6+ probe and in-scope column scan), sourced by `preflight-check.sh` and `run-migration.sh` (not run directly) |
| `run-migration.sh` | Migrate | Start a pgcopydb clone --follow migration |
| `start-migration-screen.sh` | Migrate | Run the migration in a detached screen session. |
| `check-migration-status.sh` | Monitor | Migration progress dashboard |
| `check-copy-progress.sh` | Monitor | Rows copied, row estimate, and ETA for each running COPY task (table or split part) |
| `check-copy-stall.sh` | Monitor | Diagnose a stalled/slow COPY on the target (locks, waits, vacuums, throughput) |
| `check-cdc-status.sh` | Monitor | CDC replication progress and health |
| `check-log-errors.sh` | Monitor | Group the errors in `migration.log` by category (restore object type, replication slot, connection, CDC) |
| `slack-migration-alerts.sh` | Monitor | Slack alerts |
| `emergency-stop.sh` | Recovery | Immediately stop a running migration and all subprocesses |
| `resume-migration.sh` | Recovery | Resume an interrupted migration (full clone + CDC) |
| `resume-cdc.sh` | Recovery | Resume only the CDC phase (skips clone) |
| `start-resume-cdc-screen.sh` | Recovery | Run `resume-cdc.sh` in a detached screen session |
| `target-clean.sh` | Recovery | Wipe target database for re-migration (prompts for confirmation) |
| `drop-replication-slots.sh` | Cleanup | Remove replication slots, the pgoutput publication, and origins |
| `stop-cdc.sh` | Cutover | Set CDC endpoint via SQLite to initiate cutover |
| `verify-migration.sh` | Cutover | Verify schema and data consistency between source and target |

## Critical Warnings

- **Do not use `pgcopydb --restart`** — it wipes the CDC directory and SQLite catalogs without cleaning the target database or correcting previous failures. To start over, use `~/target-clean.sh` + `~/drop-replication-slots.sh` + `~/start-migration-screen.sh` instead.
- **Always clean up replication slots** when done — unconsumed slots cause unbounded WAL growth on the source.
- **Verify extension filtering after STEP 1** — if `s_depend` count is 0, extension-owned objects won't be excluded.
