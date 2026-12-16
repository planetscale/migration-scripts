# Neki import: source preflight

An import into Neki, PlanetScale's sharded Postgres, copies your tables from your PostgreSQL database and then keeps replicating from it until you cut over. For that, the source needs some roles, grants and settings in place. `source-preflight.sql` checks all of them in one run, makes the role changes it can when you ask it to, and ends with one line to send back to PlanetScale.

## What it checks

| Check | Why | With `apply=on` |
|---|---|---|
| The import login can log in and has REPLICATION (on the Amazon RDS or Aurora engine: membership in `rds_replication`) | Logical replication needs it | `ALTER ROLE ... REPLICATION`, or `GRANT rds_replication TO ...` on RDS |
| The import login inherits the owner of every table and sequence it imports | Publishing a table and setting its replica identity need the owner's privileges. A membership held `WITH ADMIN` only doesn't count | `GRANT <owner> TO <import login> WITH INHERIT TRUE, SET FALSE` |
| The import login has `CONNECT` and `CREATE` on the database, and `USAGE` on every schema it imports | Neki creates its own schema and its publications on the source as the import login. Owning a table doesn't give access to its schema | `GRANT CONNECT, CREATE ON DATABASE ...`, `GRANT USAGE ON SCHEMA ...` |
| Tables that `FORCE ROW LEVEL SECURITY` | Inheriting the owner bypasses row-level security, except on these. Without `BYPASSRLS`, the import would copy only the rows their policies allow, and report no error | `ALTER ROLE ... BYPASSRLS` |
| `wal_level = logical` | Logical replication. On Amazon RDS or Aurora, Google Cloud SQL, AlloyDB and Azure, the message names the parameter or flag to set | reported only (needs a restart) |
| Replication slots and WAL senders: 2 free per target shard (observed). Neki slots already present are flagged as leftovers from an earlier import, which hold WAL back | Each target shard replicates from the source | reported only (needs a restart) |
| `max_slot_wal_keep_size` is `-1` (warning if not) | A slot that falls further behind than this limit is invalidated, and the import starts over | reported only |
| `wal_sender_timeout` (information) | Replication connections silent for longer are dropped | reported only |
| `max_connections`: 4 per target shard and about 20 for Neki's connection pool (observed), plus your application | Neki holds these connections while your traffic is on the source | reported only (needs a restart) |
| No open prepared transactions (warning if any) | Creating a replication slot waits for them | reported only |
| Existing publications (warning for `FOR ALL TABLES`) | One left over from an earlier migration still covers every table you import | reported only |
| The import login may `SET session_replication_role` | Reverse replication, which keeps the source current after cutover so you can switch back | `GRANT SET ON PARAMETER session_replication_role TO ...` |
| Each **router login** has a role of the same name on the source, the import login may `SET ROLE` to it, and it has table privileges and `USAGE` on their schemas | Before cutover, and after a switch back, queries through the Neki router run on your source under the router login's name | Creates a missing role `NOLOGIN` with `pg_read_all_data` and `pg_write_all_data` (or as `router_privileges` says), and grants the membership. It never changes an existing role's privileges, and never grants `SET` on a superuser, which would let the import login act as one |
| The grants on schema `public` | PlanetScale applies the same grants on the target before the import | reported for PlanetScale (`target_sql`) |

## Running it

You need PostgreSQL 14 or later and psql 10 or later. PlanetScale will tell you the import login's name and the number of target shards.

**Router logins** are the logins your application will use with the Neki router before cutover. If nothing connects through the router until the import is complete, leave them out.

Run the preflight on the source **primary**, connected to the database being imported, as an admin. That means a superuser, or a role with `CREATEROLE` and `ADMIN` on the table owners; on a managed service, its admin role. Connect directly, not through a connection pooler (on Supabase, use the direct connection string). Preview first:

```bash
psql "<admin connection to the source database>" -X -f source-preflight.sql -v import_login=<import login> -v target_shards=<shards> -v router_logins=<login1,login2> -v app_connections=<peak connections>
```

Then apply the changes:

```bash
psql "<admin connection to the source database>" -X -f source-preflight.sql -v import_login=<import login> -v target_shards=<shards> -v router_logins=<login1,login2> -v app_connections=<peak connections> -v apply=on
```

| Option | Default | Meaning |
|---|---|---|
| `import_login` | required | The login PlanetScale's import connects as |
| `target_shards` | required | The number of shards on the Neki target |
| `router_logins` | none | Comma-separated logins that will use the Neki router before cutover |
| `app_connections` | the client connections open now | Your application's peak connection count |
| `schemas` | every schema with tables | Comma-separated schemas to import. A name that doesn't exist is reported |
| `router_privileges` | `readwrite` | Table access for router roles the script creates: `readwrite`, `read` or `none` |
| `conns_per_stream`, `sidecar_pool` | 4, 20 | Override the observed connection figures |
| `apply` | `off` | `on` makes the role changes; any other value is refused |

**The preview only reads.** It runs SELECTs and sets session settings, with no DDL, so it is safe while an import is already running. It also runs with `default_transaction_read_only` on, so any write would fail.

**With `apply=on`,** each planned statement runs on its own. A failed one is printed with its error, and the rest still run. The checks then run again.

**What the grants allow:** they let PlanetScale's import login act as your table owners and router roles on the source. Inheriting the owners lets it publish tables and set replica identity. The router-role membership lets the Neki router run your application's queries under the same role names before cutover.

## Sending the result

The last line of the output starts with `NEKI_SOURCE_PREFLIGHT_JSON`. Send it to PlanetScale. It holds settings, role names and grants, no data and no passwords.

- `ready` is `true` when no check needs a change. Warnings don't stop it.
- `checks` has each check's status (`ok`, `fix`, `action`, `warn` or `info`) and details. `fix` means `apply=on` can resolve it; `action` needs you, for example a setting that needs a restart, though `apply=on` still makes the part it can, such as one of several missing grants; `warn` is worth fixing before the import but doesn't block it.
- `platform` is where the source seems to run: RDS or Aurora from the engine's own `rds.logical_replication` setting, the others from the admin roles those services create. It only shapes advice.
- `budget` has the numbers behind the slot, WAL sender and connection checks.
- `attempted` lists what `apply=on` ran. The recheck in `checks` shows what took.
- `target_sql` is the `public` schema grants for the target.

## Tests

`test/run.sh [image]` loads `test/fixture.sql` into throwaway Docker containers, using an image you already have (`postgres:17` by default; it never pulls). It runs the preflight in twenty-one passes and asserts on each one's JSON line, and on a few catalog facts:

- as a non-superuser admin, preview and apply;
- as the import login itself;
- with Cloud SQL's admin role present, and with RDS's roles restored onto plain PostgreSQL;
- as a superuser on settings sized for 17 shards;
- with a superuser router login and a read-only one;
- with a leftover Neki slot;
- with RDS-style `rds_replication`;
- with a slot WAL limit, a `FOR ALL TABLES` publication, a table that forces row-level security, schemas the import login can't use, and an open prepared transaction;
- with a membership from another grantor, a read-only router role, a router role missing schema `USAGE`, mixed grant options on `public`, an invalid `apply` and a misspelt schema;
- with a role that owns tables and is also a router login (one apply reaches `ready`, a second changes nothing), and with an option the import login already holds.

A missing JSON line or a psql error fails the run. `PREFLIGHT=<modified copy> test/run.sh` runs a modified script, for checking that the tests catch a broken one.

The tests pass on PostgreSQL 17 and 18. They haven't run on 14 and 15, where the script takes different paths. Before 16 there are no membership options: a `NOINHERIT` import login is given `INHERIT`, and a `CREATEROLE` admin can grant memberships without `ADMIN`. Before 15 there are no parameter privileges.

## Caveats

- The connection and slot figures marked observed were measured on Neki and may change with it. Override them with `conns_per_stream` and `sidecar_pool` if PlanetScale gives you different ones.
- By default, the application's connections are the client connections open now, less Neki's own. Pass `app_connections` for your real peak.
- Without `pg_read_all_stats`, other users' rows in `pg_stat_activity` hide their type. A hidden row with a user counts as a client connection, which can overcount by one or two.
