-- Neki import: source preflight. Checks, and with apply=on fixes, the roles, grants and settings a Neki import
-- needs on its external PostgreSQL source, then prints one JSON line to send back to PlanetScale.
--
-- Run it on the source's PRIMARY, connected to the database being imported, as an admin: a superuser, or a role
-- with CREATEROLE and ADMIN on the table owners (on PlanetScale Postgres, a role that inherits postgres).
-- Preview first (read-only: SELECTs and session settings only), then apply:
--
--   psql "<admin connection to the source database>" -X -f source-preflight.sql \
--     -v import_login=<login> -v target_shards=<n> [-v router_logins=<a,b>] [-v app_connections=<peak>]
--   ... then the same with -v apply=on
--
-- Optional: -v schemas=<a,b> (default: every schema with tables), -v router_privileges=readwrite|read|none
-- (for router roles this script creates; default readwrite), -v conns_per_stream=4, -v sidecar_pool=20.
-- Settings that need a restart (wal_level, max_connections, max_replication_slots, max_wal_senders) are reported,
-- never changed. Needs PostgreSQL 14+ and psql 10+. Tested on PostgreSQL 17 and 18.

\set ON_ERROR_STOP on
\set QUIET on
\pset footer off
\pset null '-'

-- Parameters.
\if :{?import_login}
\else
  \echo 'Missing -v import_login=<login>: the login PlanetScale gave you for the import.'
  \quit
\endif
\if :{?target_shards}
\else
  \echo 'Missing -v target_shards=<n>: the number of shards on the Neki target.'
  \quit
\endif
\if :{?router_logins}
\else
  \set router_logins ''
\endif
\if :{?router_privileges}
\else
  \set router_privileges readwrite
\endif
\if :{?app_connections}
\else
  \set app_connections ''
\endif
\if :{?schemas}
\else
  \set schemas ''
\endif
\if :{?conns_per_stream}
\else
  \set conns_per_stream 4
\endif
\if :{?sidecar_pool}
\else
  \set sidecar_pool 20
\endif
\if :{?apply}
\else
  \set apply off
\endif

SET application_name = 'neki-source-preflight';
SET statement_timeout = '60s';
SET lock_timeout = '10s';
-- Read-only until apply=on makes its changes: any accidental write fails.
SET default_transaction_read_only = on;

-- Refuse early on anything the checks can't work with.
SELECT pg_is_in_recovery() AS pf_standby,
       current_setting('server_version_num')::int < 140000 AS pf_too_old,
       current_setting('server_version_num')::int >= 150000 AS pf_v15,
       NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'import_login') AS pf_no_login,
       NOT (:'target_shards' ~ '^[1-9][0-9]*$' AND :'conns_per_stream' ~ '^[0-9]+$' AND :'sidecar_pool' ~ '^[0-9]+$'
            AND :'app_connections' ~ '^[0-9]*$' AND :'router_privileges' IN ('readwrite', 'read', 'none')
            AND :'apply' IN ('on', 'off')) AS pf_bad_args
\gset
\if :pf_standby
  \echo 'This server is a standby. Run the preflight on the primary.'
  \quit
\endif
\if :pf_too_old
  \echo 'This preflight needs PostgreSQL 14 or later.'
  \quit
\endif
\if :pf_bad_args
  \echo 'Check the arguments: target_shards, conns_per_stream, sidecar_pool and app_connections are whole numbers; router_privileges is readwrite, read or none; apply is on or off.'
  \quit
\endif
\if :pf_no_login
  \echo 'The import login' :'import_login' 'does not exist on this server. Create it first, or check the name.'
  \quit
\endif

-- The checks read their parameters from session settings, so the same query text can run before and after apply.
SELECT set_config('neki_pf.import_login', :'import_login', false) AS a,
       set_config('neki_pf.router_logins', :'router_logins', false) AS b,
       set_config('neki_pf.router_privileges', :'router_privileges', false) AS c,
       set_config('neki_pf.target_shards', :'target_shards', false) AS d,
       set_config('neki_pf.app_connections', :'app_connections', false) AS e,
       set_config('neki_pf.schemas', :'schemas', false) AS f,
       set_config('neki_pf.conns_per_stream', :'conns_per_stream', false) AS g,
       set_config('neki_pf.sidecar_pool', :'sidecar_pool', false) AS h,
       set_config('neki_pf.apply', :'apply', false) AS i
\gset pf_ignore_

-- session_replication_role privileges exist from PostgreSQL 15; before that only a superuser may set it.
\if :pf_v15
  SELECT $pf$
  SELECT set_config('neki_pf.srr_login', has_parameter_privilege(current_setting('neki_pf.import_login'), 'session_replication_role', 'SET')::text, false) AS a,
         set_config('neki_pf.srr_grant', ((SELECT rolsuper FROM pg_roles WHERE rolname = current_user)
                                          OR has_parameter_privilege(current_user, 'session_replication_role', 'SET WITH GRANT OPTION'))::text, false) AS b
  $pf$ AS pf_srr_sql
  \gset
\else
  SELECT $pf$
  SELECT set_config('neki_pf.srr_login', '', false) AS a, set_config('neki_pf.srr_grant', '', false) AS b
  $pf$ AS pf_srr_sql
  \gset
\endif

-- The checks, as one JSON document. Each check: item, status (ok, fix, action, warn, info), detail, and the statements
-- that fix it when this login can run them. Figures marked "observed" were measured on Neki and may change with it.
SELECT $pf$
WITH p AS (
  SELECT r.rolname::text AS il, r.oid AS il_oid, r.rolcanlogin AS il_login, r.rolreplication AS il_repl,
         r.rolsuper AS il_super, r.rolinherit AS il_inherit,
         -- Amazon RDS grants logical replication through membership in rds_replication, not the REPLICATION attribute.
         -- Only on the RDS engine: a dump restored elsewhere brings the role but not the engine's setting.
         rds.oid IS NOT NULL AND current_setting('rds.logical_replication', true) IS NOT NULL AS on_rds,
         rds.oid IS NOT NULL AND current_setting('rds.logical_replication', true) IS NOT NULL
           AND coalesce(pg_has_role(r.oid, rds.oid, 'USAGE'), false) AS il_rds_repl,
         coalesce(pg_has_role(current_user, rds.oid, 'MEMBER WITH ADMIN OPTION'), false)
           -- Before PostgreSQL 16, CREATEROLE could grant membership in any role that isn't a superuser.
           OR (current_setting('server_version_num')::int < 160000 AND me.rolcreaterole) AS me_admin_rds,
         coalesce((SELECT array_agg(d.x ORDER BY d.o)
                   FROM (SELECT btrim(x) AS x, min(o) AS o
                         FROM unnest(string_to_array(current_setting('neki_pf.router_logins'), ',')) WITH ORDINALITY u(x, o)
                         WHERE btrim(x) <> '' GROUP BY btrim(x)) d), '{}'::text[]) AS rl,
         current_setting('neki_pf.router_privileges') AS rpriv,
         current_setting('neki_pf.target_shards')::int AS shards,
         nullif(current_setting('neki_pf.app_connections'), '')::int AS app,
         (SELECT array_agg(btrim(x)) FROM unnest(string_to_array(current_setting('neki_pf.schemas'), ',')) u(x)
          WHERE btrim(x) <> '') AS schemas,
         current_setting('neki_pf.conns_per_stream')::int AS cps,
         current_setting('neki_pf.sidecar_pool')::int AS pool,
         current_setting('server_version_num')::int AS ver,
         r.rolbypassrls AS il_bypassrls,
         me.rolsuper AS me_super, me.rolcreaterole AS me_createrole, me.rolreplication AS me_repl,
         me.rolbypassrls AS me_bypassrls,
         pg_has_role(current_user, r.oid, 'MEMBER WITH ADMIN OPTION') AS me_admin_il,
         -- The platform: RDS from its engine setting, the others from the admin role each service creates. Advice only.
         CASE WHEN current_setting('rds.logical_replication', true) IS NOT NULL THEN 'Amazon RDS or Aurora'
              WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'alloydbsuperuser') THEN 'Google AlloyDB'
              WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cloudsqlsuperuser') THEN 'Google Cloud SQL'
              WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'azure_pg_admin') THEN 'Azure Database for PostgreSQL'
              ELSE 'PostgreSQL' END AS platform,
         nullif(current_setting('neki_pf.srr_login'), '')::boolean AS srr_login,
         nullif(current_setting('neki_pf.srr_grant'), '')::boolean AS srr_grant
  FROM pg_roles r CROSS JOIN pg_roles me LEFT JOIN pg_roles rds ON rds.rolname = 'rds_replication'
  WHERE r.rolname = current_setting('neki_pf.import_login') AND me.rolname = current_user
),
-- Schemas to import: the ones named, or every schema that holds a table not owned by an extension.
sch AS (
  SELECT n.oid, n.nspname, n.nspowner, n.nspacl
  FROM pg_namespace n, p
  WHERE CASE WHEN p.schemas IS NOT NULL THEN n.nspname = ANY (p.schemas)
             ELSE n.nspname !~ '^pg_' AND n.nspname NOT IN ('information_schema', '__neki')
                  AND EXISTS (SELECT 1 FROM pg_class c
                              WHERE c.relnamespace = n.oid AND c.relkind IN ('r', 'p')
                                AND NOT EXISTS (SELECT 1 FROM pg_depend d
                                                WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e'))
        END
),
rels AS (
  SELECT c.oid, c.relkind, c.relowner
  FROM pg_class c JOIN sch s ON s.oid = c.relnamespace
  WHERE c.relkind IN ('r', 'p', 'S')
    AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')
),
-- Publishing a table and setting its replica identity need its owner's privileges, so the import login must
-- inherit every owner (a membership held WITH ADMIN only doesn't count).
own AS (
  SELECT o.oid AS owner_oid, o.rolname::text AS owner, o.rolsuper AS owner_super,
         count(*) FILTER (WHERE r.relkind IN ('r', 'p')) AS tables,
         count(*) FILTER (WHERE r.relkind = 'S') AS sequences,
         pg_has_role(p.il_oid, o.oid, 'USAGE') AS reach,
         p.me_super OR pg_has_role(current_user, o.oid, 'MEMBER WITH ADMIN OPTION')
           OR (p.ver < 160000 AND p.me_createrole AND NOT o.rolsuper) AS can_grant,
         -- On 16+ both options are spelled out: a grant by a different grantor makes a new membership, and an option
         -- left out takes its default (SET TRUE) instead of the existing membership's value. SET stays TRUE when the
         -- owner is also a router login (the router-role grant below then emits the same statement) or the import login
         -- can already SET to it, so a re-grant by the same grantor doesn't take it away.
         CASE WHEN p.ver < 160000 THEN format('GRANT %I TO %I', o.rolname, p.il)
              ELSE format('GRANT %I TO %I WITH INHERIT TRUE, SET %s', o.rolname, p.il,
                          CASE WHEN o.rolname = ANY (p.rl) OR pg_has_role(p.il_oid, o.oid, 'SET') THEN 'TRUE' ELSE 'FALSE' END) END AS fix,
         -- Before 16, a NOINHERIT login gets no privileges from any membership.
         p.ver < 160000 AND NOT p.il_inherit AND NOT p.il_super AS noinherit,
         p.me_super OR (p.me_createrole AND NOT p.il_super) AS can_fix_inherit,
         p.il
  FROM rels r JOIN pg_roles o ON o.oid = r.relowner, p
  GROUP BY o.oid, o.rolname, o.rolsuper, p.il_oid, p.il, p.me_super, p.me_createrole, p.ver, p.il_inherit, p.il_super, p.rl
),
st AS (
  SELECT current_setting('wal_level') AS wal_level,
         current_setting('max_connections')::int AS max_conn,
         current_setting('superuser_reserved_connections')::int AS su_res,
         coalesce((SELECT setting::int FROM pg_settings WHERE name = 'reserved_connections'), 0) AS res,
         current_setting('max_replication_slots')::int AS max_slots,
         current_setting('max_wal_senders')::int AS max_senders,
         -- Every slot and sender in use counts against the budget, Neki's included: the preflight is for before an
         -- import, and Neki slots then are leftovers from an aborted one, which also hold WAL back.
         (SELECT count(*) FROM pg_replication_slots) AS slots_all,
         (SELECT count(*) FROM pg_replication_slots WHERE slot_name LIKE 'neki%') AS slots_neki,
         (SELECT count(*) FROM pg_replication_slots WHERE slot_name LIKE 'neki%' AND NOT active) AS slots_neki_idle,
         (SELECT count(*) FROM pg_stat_replication) AS senders_all,
         current_setting('max_slot_wal_keep_size') AS keep_size,
         (SELECT setting::bigint FROM pg_settings WHERE name = 'max_slot_wal_keep_size') AS keep_size_mb,
         current_setting('wal_sender_timeout') AS sender_timeout,
         (SELECT count(*) FROM pg_prepared_xacts) AS prepared,
         (SELECT count(*) FROM pg_publication) AS pubs,
         (SELECT string_agg(quote_ident(pubname), ', ' ORDER BY pubname) FROM pg_publication WHERE puballtables) AS pubs_all,
         (SELECT string_agg(quote_ident(pubname), ', ' ORDER BY pubname) FROM pg_publication WHERE NOT puballtables) AS pubs_some,
         -- Without pg_read_all_stats, other sessions hide their backend type; a hidden row with a user is counted as a
         -- client (background processes have none).
         (SELECT count(*) FROM pg_stat_activity
          WHERE backend_type = 'client backend' OR (backend_type IS NULL AND usesysid IS NOT NULL)) AS clients,
         -- Neki's own connections (replicators, the external sidecar's pool, this script) aren't the application's.
         (SELECT count(*) FROM pg_stat_activity
          WHERE (backend_type = 'client backend' OR (backend_type IS NULL AND usesysid IS NOT NULL))
            AND (application_name LIKE 'neki%' OR usename = p.il)) AS clients_neki
  FROM p
),
need AS (
  SELECT 2 * p.shards + st.slots_all AS slots,
         2 * p.shards + st.senders_all AS senders,
         coalesce(p.app, st.clients - st.clients_neki) AS app,
         p.cps * p.shards + p.pool + coalesce(p.app, st.clients - st.clients_neki) AS conns,
         st.max_conn - st.su_res - st.res AS conns_avail
  FROM p, st
),
-- The import login needs CONNECT on the database, CREATE on it (Neki creates its own schema and its publications on the
-- source as the import login), and USAGE on each schema; owning tables doesn't give USAGE.
db AS (
  SELECT d.datname::text AS datname,
         has_database_privilege(p.il_oid, d.oid, 'CONNECT') AS connect_ok,
         has_database_privilege(p.il_oid, d.oid, 'CREATE') AS create_ok,
         p.me_super OR pg_has_role(current_user, d.datdba, 'USAGE')
           OR has_database_privilege(current_user, d.oid, 'CONNECT WITH GRANT OPTION') AS can_grant,
         p.me_super OR pg_has_role(current_user, d.datdba, 'USAGE')
           OR has_database_privilege(current_user, d.oid, 'CREATE WITH GRANT OPTION') AS can_grant_create
  FROM pg_database d, p WHERE d.datname = current_database()
),
acc AS (
  SELECT s.nspname::text AS nspname, has_schema_privilege(p.il_oid, s.oid, 'USAGE') AS usage_ok,
         -- Owning the schema gives USAGE, so a table owner grant that includes the schema owner covers it.
         EXISTS (SELECT 1 FROM own o WHERE o.owner_oid = s.nspowner AND NOT o.reach AND o.can_grant AND NOT o.owner_super
                   AND NOT (o.noinherit AND NOT o.can_fix_inherit)) AS via_owner,
         p.me_super OR pg_has_role(current_user, s.nspowner, 'USAGE')
           OR has_schema_privilege(current_user, s.oid, 'USAGE WITH GRANT OPTION') AS can_grant
  FROM sch s, p
),
-- Row-level security: inheriting a table's owner bypasses its policies, unless the table FORCEs them on the owner too.
-- Then the copy sees only the rows the policies allow, with no error, unless the import login has BYPASSRLS.
rls AS (
  SELECT count(*) FILTER (WHERE c.relrowsecurity) AS enabled,
         count(*) FILTER (WHERE c.relrowsecurity AND c.relforcerowsecurity) AS forced,
         coalesce(bool_and(pg_has_role(p.il_oid, c.relowner, 'USAGE')) FILTER (WHERE c.relrowsecurity), true) AS owners_reached
  FROM pg_class c JOIN rels r ON r.oid = c.oid, p
  WHERE c.relkind IN ('r', 'p')
),
-- Before the switch (and after a reverse) the router reaches the source through the external sidecar, which runs
-- SET ROLE <the router client's login> on each source connection. Each such login needs a same-named role here,
-- the import login's SET membership in it, and its own table privileges.
rl AS (
  SELECT u.name, u.o, r.oid AS r_oid, coalesce(r.rolsuper, false) AS r_super,
         CASE WHEN r.oid IS NULL THEN NULL
              WHEN p.ver >= 160000 THEN pg_has_role(p.il_oid, r.oid, 'SET')
              ELSE pg_has_role(p.il_oid, r.oid, 'MEMBER') END AS il_can_set,
         -- Table privileges don't include the schema: without USAGE on it, the role's queries fail.
         (SELECT string_agg(s.nspname, ', ' ORDER BY s.nspname) FROM sch s
          WHERE EXISTS (SELECT 1 FROM pg_class c WHERE c.relnamespace = s.oid AND c.oid IN (SELECT t.oid FROM rels t))
            AND NOT has_schema_privilege(r.oid, s.oid, 'USAGE')) AS no_usage,
         (SELECT count(*) FROM rels t WHERE t.relkind IN ('r', 'p')) AS n_tables,
         (SELECT count(*) FROM rels t WHERE t.relkind = 'S') AS n_seqs,
         (SELECT count(*) FROM rels t WHERE t.relkind IN ('r', 'p') AND NOT has_table_privilege(r.oid, t.oid, 'SELECT')) AS no_select,
         (SELECT count(*) FROM rels t WHERE t.relkind IN ('r', 'p')
            AND NOT (has_table_privilege(r.oid, t.oid, 'INSERT') AND has_table_privilege(r.oid, t.oid, 'UPDATE')
                     AND has_table_privilege(r.oid, t.oid, 'DELETE'))) AS no_write,
         -- CASE, so the sequence check never meets a table (the planner may order the WHERE terms either way).
         (SELECT count(*) FROM rels t
          WHERE CASE WHEN t.relkind = 'S'
                     THEN NOT (has_sequence_privilege(r.oid, t.oid, 'USAGE') OR has_sequence_privilege(r.oid, t.oid, 'UPDATE'))
                     ELSE false END) AS no_seq,
         p.me_super OR (r.oid IS NOT NULL AND pg_has_role(current_user, r.oid, 'MEMBER WITH ADMIN OPTION'))
           OR (p.ver < 160000 AND p.me_createrole AND r.oid IS NOT NULL AND NOT r.rolsuper) AS can_grant_member,
         p.me_super OR p.me_createrole AS can_create,
         -- Only the predefined roles router_privileges asks for.
         p.me_super OR (p.ver < 160000 AND p.me_createrole)
           OR ((p.rpriv = 'none' OR pg_has_role(current_user, 'pg_read_all_data', 'MEMBER WITH ADMIN OPTION'))
               AND (p.rpriv <> 'readwrite' OR pg_has_role(current_user, 'pg_write_all_data', 'MEMBER WITH ADMIN OPTION'))) AS can_grant_predef,
         -- The mirror of the owner grant: INHERIT stays TRUE when the role owns tables to import or is inherited already.
         r.oid IS NOT NULL AND (EXISTS (SELECT 1 FROM own o WHERE o.owner_oid = r.oid) OR pg_has_role(p.il_oid, r.oid, 'USAGE')) AS keep_inherit,
         p.il, p.rpriv, p.ver
  FROM p CROSS JOIN LATERAL unnest(p.rl) WITH ORDINALITY AS u(name, o) LEFT JOIN pg_roles r ON r.rolname = u.name
),
rl_checks AS (
  SELECT 30 + rl.o AS ord, 'router login ' || rl.name AS item,
         CASE WHEN rl.r_oid IS NULL THEN CASE WHEN rl.can_create AND (rl.rpriv = 'none' OR rl.can_grant_predef) THEN 'fix' ELSE 'action' END
              -- A superuser has every table privilege, but the sidecar's SET ROLE still needs the membership. This
              -- script won't grant it: SET on a superuser role would let the import login act as a superuser.
              WHEN rl.r_super THEN CASE WHEN rl.il_can_set THEN 'ok' ELSE 'action' END
              WHEN NOT rl.il_can_set AND NOT rl.can_grant_member THEN 'action'
              WHEN rl.no_select > 0 OR rl.no_usage IS NOT NULL OR (rl.rpriv = 'readwrite' AND (rl.no_write > 0 OR rl.no_seq > 0)) THEN 'action'
              WHEN NOT rl.il_can_set THEN 'fix'
              ELSE 'ok' END AS status,
         CASE WHEN rl.r_oid IS NULL THEN
                format('no role %s here; %s', rl.name,
                       CASE WHEN NOT rl.can_create THEN 'you need CREATEROLE to create it'
                            WHEN rl.rpriv <> 'none' AND NOT rl.can_grant_predef
                              THEN format('it can be created, but you lack ADMIN on %s to give it table access',
                                          CASE rl.rpriv WHEN 'readwrite' THEN 'pg_read_all_data and pg_write_all_data' ELSE 'pg_read_all_data' END)
                            ELSE format('creates it NOLOGIN with %s access and lets %s SET ROLE to it',
                                        CASE rl.rpriv WHEN 'readwrite' THEN 'read and write' WHEN 'read' THEN 'read' ELSE 'no table' END, rl.il) END)
              ELSE format('exists; %s %s SET ROLE to it; of %s tables it lacks SELECT on %s and INSERT/UPDATE/DELETE on %s, and %s of %s sequences%s%s',
                          rl.il, CASE WHEN rl.il_can_set THEN 'can' ELSE 'cannot' END,
                          rl.n_tables, rl.no_select, rl.no_write, rl.no_seq, rl.n_seqs,
                          CASE WHEN rl.no_usage IS NOT NULL THEN format('; no USAGE on schema %s', rl.no_usage) ELSE '' END,
                          CASE WHEN rl.r_super AND NOT rl.il_can_set
                                 THEN format('; %s is a superuser, so letting %s SET ROLE to it would let %s act as one: route that client through a non-superuser login, or run GRANT %I TO %I yourself',
                                             rl.name, rl.il, rl.il, rl.name, rl.il)
                               WHEN NOT rl.il_can_set AND NOT rl.can_grant_member THEN format('; you lack ADMIN on %s to grant it', rl.name)
                               WHEN rl.no_select > 0 OR rl.no_usage IS NOT NULL OR (rl.rpriv = 'readwrite' AND (rl.no_write > 0 OR rl.no_seq > 0))
                                 THEN '; grant it what it has on the target (this script leaves an existing role''s privileges alone)'
                               ELSE '' END) END AS detail,
         CASE WHEN rl.r_oid IS NULL AND rl.can_create AND (rl.rpriv = 'none' OR rl.can_grant_predef) THEN
                ARRAY[format('CREATE ROLE %I NOLOGIN', rl.name),
                      CASE WHEN rl.ver >= 160000 THEN format('GRANT %I TO %I WITH INHERIT FALSE, SET TRUE', rl.name, rl.il)
                           ELSE format('GRANT %I TO %I', rl.name, rl.il) END]
                || CASE rl.rpriv WHEN 'readwrite' THEN ARRAY[format('GRANT pg_read_all_data, pg_write_all_data TO %I', rl.name)]
                                 WHEN 'read' THEN ARRAY[format('GRANT pg_read_all_data TO %I', rl.name)]
                                 ELSE '{}'::text[] END
              WHEN rl.r_oid IS NOT NULL AND NOT rl.r_super AND NOT rl.il_can_set AND rl.can_grant_member THEN
                ARRAY[CASE WHEN rl.ver < 160000 THEN format('GRANT %I TO %I', rl.name, rl.il)
                           ELSE format('GRANT %I TO %I WITH INHERIT %s, SET TRUE', rl.name, rl.il,
                                       CASE WHEN rl.keep_inherit THEN 'TRUE' ELSE 'FALSE' END) END]
              ELSE '{}'::text[] END AS fixes
  FROM rl
),
checks AS (
  -- Only when -v schemas names them: a misspelt one would otherwise just drop out of the import.
  SELECT 0 AS ord, 'schemas' AS item, CASE WHEN m.missing IS NULL THEN 'ok' ELSE 'action' END AS status,
         CASE WHEN m.missing IS NULL THEN format('importing %s', array_to_string(p.schemas, ', '))
              ELSE format('no schema named %s here; check -v schemas', m.missing) END AS detail,
         '{}'::text[] AS fixes
  FROM p CROSS JOIN LATERAL (SELECT string_agg(x, ', ' ORDER BY x) AS missing FROM unnest(p.schemas) x
                             WHERE NOT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = x)) m
  WHERE p.schemas IS NOT NULL
  UNION ALL
  SELECT 1, 'import login',
         CASE WHEN NOT p.il_login THEN 'action' WHEN p.il_super OR p.il_repl OR p.il_rds_repl THEN 'ok'
              WHEN p.on_rds THEN CASE WHEN p.me_super OR p.me_admin_rds THEN 'fix' ELSE 'action' END
              WHEN p.me_super OR (p.ver >= 160000 AND p.me_createrole AND p.me_repl
                                  AND pg_has_role(current_user, p.il_oid, 'MEMBER WITH ADMIN OPTION')) THEN 'fix'
              ELSE 'action' END AS status,
         format('%s %s and %s', p.il, CASE WHEN p.il_login THEN 'can log in' ELSE 'CANNOT log in' END,
                CASE WHEN p.il_super THEN 'is a superuser' WHEN p.il_repl THEN 'has REPLICATION'
                     WHEN p.il_rds_repl THEN 'is a member of rds_replication'
                     WHEN p.on_rds THEN 'is not a member of rds_replication, which logical replication on Amazon RDS needs'
                     ELSE 'lacks REPLICATION, which logical replication needs' END) AS detail,
         CASE WHEN NOT p.il_login OR p.il_super OR p.il_repl OR p.il_rds_repl THEN '{}'::text[]
              WHEN p.on_rds THEN CASE WHEN p.me_super OR p.me_admin_rds
                                      THEN ARRAY[format(CASE WHEN p.ver >= 160000 THEN 'GRANT rds_replication TO %I WITH INHERIT TRUE, SET FALSE' ELSE 'GRANT rds_replication TO %I' END, p.il)] ELSE '{}'::text[] END
              WHEN p.me_super OR (p.ver >= 160000 AND p.me_createrole AND p.me_repl
                                  AND pg_has_role(current_user, p.il_oid, 'MEMBER WITH ADMIN OPTION'))
                THEN ARRAY[format('ALTER ROLE %I REPLICATION', p.il)]
              ELSE '{}'::text[] END AS fixes
  FROM p
  UNION ALL
  SELECT 2, 'table owners',
         CASE WHEN count(*) = 0 THEN 'action'
              WHEN bool_and(o.reach) THEN 'ok'
              WHEN bool_and(o.reach OR (o.can_grant AND NOT o.owner_super))
                   AND NOT (bool_or(o.noinherit) AND NOT bool_or(o.can_fix_inherit)) THEN 'fix'
              ELSE 'action' END,
         CASE WHEN count(*) = 0 THEN 'no tables found in the schemas to import; check -v schemas'
              ELSE format('%s tables and %s sequences in %s, owned by %s; %s',
                          sum(o.tables), sum(o.sequences), (SELECT string_agg(nspname, ', ' ORDER BY nspname) FROM sch),
                          string_agg(o.owner, ', ' ORDER BY o.owner),
                          CASE WHEN bool_and(o.reach) THEN 'the import login inherits every owner'
                               ELSE 'the import login does not inherit: ' ||
                                    string_agg(format('%s (%s tables, %s sequences%s)', o.owner, o.tables, o.sequences,
                                                      CASE WHEN o.owner_super THEN '; a superuser, so change the owner instead'
                                                           WHEN NOT o.can_grant THEN format('; you lack ADMIN on %s to grant it', o.owner)
                                                           ELSE '' END), '; ' ORDER BY o.owner) FILTER (WHERE NOT o.reach)
                                    || CASE WHEN bool_or(o.noinherit)
                                            THEN format('; %s is NOINHERIT, which before PostgreSQL 16 means no membership passes it privileges, so it needs INHERIT', max(o.il))
                                            ELSE '' END END) END,
         CASE WHEN NOT bool_and(o.reach) AND bool_or(o.noinherit) AND bool_or(o.can_fix_inherit)
              THEN ARRAY[format('ALTER ROLE %I INHERIT', max(o.il))] ELSE '{}'::text[] END
         || coalesce(array_agg(o.fix ORDER BY o.owner) FILTER (WHERE NOT o.reach AND o.can_grant AND NOT o.owner_super), '{}'::text[])
  FROM own o
  UNION ALL
  SELECT 3, 'database and schema access',
         CASE WHEN db.connect_ok AND db.create_ok AND coalesce(bool_and(a.usage_ok), true) THEN 'ok'
              WHEN (db.connect_ok OR db.can_grant) AND (db.create_ok OR db.can_grant_create)
                   AND coalesce(bool_and(a.usage_ok OR a.via_owner OR a.can_grant), true) THEN 'fix'
              ELSE 'action' END,
         format('%s %s CONNECT and %s CREATE on %s (Neki creates its schema and publications there as the import login)%s; %s',
                p.il, CASE WHEN db.connect_ok THEN 'has' ELSE 'lacks' END, CASE WHEN db.create_ok THEN 'has' ELSE 'lacks' END, db.datname,
                CASE WHEN (db.connect_ok OR db.can_grant) AND (db.create_ok OR db.can_grant_create) THEN ''
                     ELSE format(', and you cannot grant %s', concat_ws(' or ', CASE WHEN NOT db.connect_ok AND NOT db.can_grant THEN 'CONNECT' END,
                                                                       CASE WHEN NOT db.create_ok AND NOT db.can_grant_create THEN 'CREATE' END)) END,
                CASE WHEN coalesce(bool_and(a.usage_ok), true) THEN 'USAGE on every schema to import'
                     ELSE 'no USAGE on ' || string_agg(a.nspname || CASE WHEN a.via_owner THEN ' (comes with the table owner grant)'
                                                                        WHEN NOT a.can_grant THEN ' (you cannot grant it)' ELSE '' END,
                                                       ', ' ORDER BY a.nspname) FILTER (WHERE NOT a.usage_ok) END),
         CASE WHEN (NOT db.connect_ok AND db.can_grant) OR (NOT db.create_ok AND db.can_grant_create)
              THEN ARRAY[format('GRANT %s ON DATABASE %I TO %I',
                                concat_ws(', ', CASE WHEN NOT db.connect_ok AND db.can_grant THEN 'CONNECT' END,
                                                CASE WHEN NOT db.create_ok AND db.can_grant_create THEN 'CREATE' END), db.datname, p.il)]
              ELSE '{}'::text[] END
         || coalesce(array_agg(format('GRANT USAGE ON SCHEMA %I TO %I', a.nspname, p.il) ORDER BY a.nspname)
                       FILTER (WHERE NOT a.usage_ok AND NOT a.via_owner AND a.can_grant), '{}'::text[])
  FROM db CROSS JOIN p LEFT JOIN acc a ON true
  GROUP BY db.datname, db.connect_ok, db.create_ok, db.can_grant, db.can_grant_create, p.il
  UNION ALL
  SELECT 4, 'row-level security',
         CASE WHEN rls.forced = 0 OR p.il_super OR p.il_bypassrls THEN 'ok'
              WHEN p.me_super OR (p.ver >= 160000 AND p.me_createrole AND p.me_bypassrls AND p.me_admin_il) THEN 'fix'
              ELSE 'action' END,
         CASE WHEN rls.enabled = 0 THEN 'no table to import has row-level security'
              WHEN rls.forced = 0 OR p.il_super OR p.il_bypassrls
                THEN format('%s tables have row-level security; %s', rls.enabled,
                            CASE WHEN p.il_super THEN format('%s reads them in full (superuser)', p.il)
                                 WHEN p.il_bypassrls THEN format('%s reads them in full (BYPASSRLS)', p.il)
                                 WHEN rls.owners_reached THEN format('%s reads them in full as a member of their owner', p.il)
                                 ELSE format('%s will read them in full once it inherits their owner (see table owners)', p.il) END)
              ELSE format('%s of %s tables with row-level security FORCE it on their owner too, so the import would copy only the rows their policies allow, without an error: %s needs BYPASSRLS',
                          rls.forced, rls.enabled, p.il) END,
         CASE WHEN rls.forced > 0 AND NOT (p.il_super OR p.il_bypassrls)
                   AND (p.me_super OR (p.ver >= 160000 AND p.me_createrole AND p.me_bypassrls AND p.me_admin_il))
              THEN ARRAY[format('ALTER ROLE %I BYPASSRLS', p.il)] ELSE '{}'::text[] END
  FROM rls, p
  UNION ALL
  SELECT 5, 'wal_level', CASE WHEN st.wal_level = 'logical' THEN 'ok' ELSE 'action' END,
         CASE WHEN st.wal_level = 'logical' THEN 'logical'
              ELSE format('%s on %s: %s', st.wal_level, p.platform,
                          CASE p.platform
                            WHEN 'Amazon RDS or Aurora' THEN 'set rds.logical_replication = 1 in the parameter group and reboot'
                            WHEN 'Google AlloyDB' THEN 'set the alloydb.logical_decoding flag to on and restart'
                            WHEN 'Google Cloud SQL' THEN 'set the cloudsql.logical_decoding flag to on and restart'
                            WHEN 'Azure Database for PostgreSQL' THEN 'set the wal_level server parameter to logical and restart'
                            ELSE 'set wal_level = logical and restart' END) END, '{}'::text[]
  FROM st, p
  UNION ALL
  SELECT 6, 'replication slots',
         CASE WHEN st.max_slots >= need.slots AND st.slots_neki = 0 THEN 'ok' ELSE 'action' END,
         format('max_replication_slots %s, %s in use; a %s-shard import needs %s free, 2 per target shard (observed), so at least %s%s%s',
                st.max_slots, st.slots_all, p.shards, 2 * p.shards, need.slots,
                CASE WHEN st.max_slots >= need.slots THEN '' ELSE ': raise it (restart)' END,
                CASE WHEN st.slots_neki = 0 THEN ''
                     ELSE format('. %s of the slots in use are Neki''s (%s inactive): from an aborted import, drop them (they hold WAL back); from a running one, this preflight is for before an import',
                                 st.slots_neki, st.slots_neki_idle) END), '{}'::text[]
  FROM st, need, p
  UNION ALL
  SELECT 7, 'max_slot_wal_keep_size', CASE WHEN st.keep_size_mb = -1 THEN 'ok' ELSE 'warn' END,
         CASE WHEN st.keep_size_mb = -1 THEN '-1 (unlimited)'
              ELSE format('%s: a slot that falls further behind than this is invalidated, and the import has to start over. Set it to -1 for the import, and watch the source disk', st.keep_size) END,
         '{}'::text[]
  FROM st
  UNION ALL
  SELECT 8, 'WAL senders', CASE WHEN st.max_senders >= need.senders THEN 'ok' ELSE 'action' END,
         format('max_wal_senders %s, %s in use; a %s-shard import needs %s free, 2 per target shard (observed), so at least %s%s',
                st.max_senders, st.senders_all, p.shards, 2 * p.shards, need.senders,
                CASE WHEN st.max_senders >= need.senders THEN '' ELSE ': raise it (restart)' END), '{}'::text[]
  FROM st, need, p
  UNION ALL
  SELECT 9, 'wal_sender_timeout', 'info',
         CASE WHEN st.sender_timeout IN ('0', '0ms', '0s') THEN '0 (disabled)'
              ELSE format('%s: replication connections silent for longer are dropped (0 disables it)', st.sender_timeout) END, '{}'::text[]
  FROM st
  UNION ALL
  SELECT 10, 'connections', CASE WHEN need.conns_avail >= need.conns THEN 'ok' ELSE 'action' END,
         format('max_connections %s, %s after reserved slots; needed about %s: %s per target shard x %s for the replicators and %s for the external sidecar (observed), while traffic is on the source, plus %s application connections (%s)%s',
                st.max_conn, need.conns_avail, need.conns, p.cps, p.shards, p.pool, need.app,
                CASE WHEN p.app IS NULL THEN 'open now; pass -v app_connections=<peak> for the real figure' ELSE 'as given' END,
                CASE WHEN need.conns_avail >= need.conns THEN ''
                     ELSE format(': raise max_connections to at least %s (restart)', need.conns + st.su_res + st.res) END), '{}'::text[]
  FROM st, need, p
  UNION ALL
  SELECT 11, 'prepared transactions', CASE WHEN st.prepared = 0 THEN 'ok' ELSE 'warn' END,
         CASE WHEN st.prepared = 0 THEN 'none'
              ELSE format('%s open: creating a replication slot waits for them, so commit or roll them back before the import', st.prepared) END,
         '{}'::text[]
  FROM st
  UNION ALL
  SELECT 12, 'publications', CASE WHEN st.pubs = 0 THEN 'ok' WHEN st.pubs_all IS NOT NULL THEN 'warn' ELSE 'info' END,
         CASE WHEN st.pubs = 0 THEN 'none'
              ELSE concat_ws('; ',
                     CASE WHEN st.pubs_all IS NOT NULL THEN format('%s FOR ALL TABLES, so covering every table to import', st.pubs_all) END,
                     CASE WHEN st.pubs_some IS NOT NULL THEN format('%s for some tables', st.pubs_some) END)
                   || '. Drop any left over from an earlier migration' END,
         '{}'::text[]
  FROM st
  UNION ALL
  SELECT 13, 'reverse replication',
         CASE WHEN p.il_super OR p.srr_login THEN 'ok' WHEN p.srr_login IS NULL THEN 'action' WHEN p.srr_grant THEN 'fix' ELSE 'action' END,
         CASE WHEN p.il_super OR p.srr_login THEN format('%s may SET session_replication_role', p.il)
              WHEN p.srr_login IS NULL THEN 'before PostgreSQL 15 only a superuser may set session_replication_role, which reverse replication needs'
              WHEN p.srr_grant THEN format('%s may not SET session_replication_role, which reverse replication needs', p.il)
              ELSE format('%s may not SET session_replication_role, which reverse replication needs, and you cannot grant it', p.il) END,
         CASE WHEN NOT p.il_super AND p.srr_login IS FALSE AND p.srr_grant
              THEN ARRAY[format('GRANT SET ON PARAMETER session_replication_role TO %I', p.il)] ELSE '{}'::text[] END
  FROM p
  UNION ALL
  SELECT ord, item, status, detail, fixes FROM rl_checks
  UNION ALL
  SELECT 90, 'schema public on the target', 'info',
         format('owner %s, ACL %s; PlanetScale mirrors this on the target before the import (see target_sql)',
                pg_get_userbyid(n.nspowner), coalesce(n.nspacl::text, 'default')), '{}'::text[]
  FROM pg_namespace n WHERE n.nspname = 'public'
)
SELECT jsonb_build_object(
  -- Bump with any change to the checks, the statements or this document's shape.
  'tool', 'neki-source-preflight', 'tool_version', '0.3.0',
  'generated_at', now(), 'server_version', current_setting('server_version'), 'platform', p.platform,
  'database', current_database(), 'run_as', current_user,
  'params', jsonb_build_object('import_login', p.il, 'target_shards', p.shards, 'router_logins', to_jsonb(p.rl),
                               'router_privileges', p.rpriv, 'app_connections', p.app,
                               'schemas', (SELECT jsonb_agg(nspname ORDER BY nspname) FROM sch),
                               'conns_per_stream', p.cps, 'sidecar_pool', p.pool, 'apply', current_setting('neki_pf.apply')),
  'ready', NOT EXISTS (SELECT 1 FROM checks WHERE status IN ('fix', 'action')),
  'budget', (SELECT jsonb_build_object('slots_max', st.max_slots, 'slots_need', need.slots, 'slots_neki', st.slots_neki,
                                       'senders_max', st.max_senders, 'senders_need', need.senders,
                                       'conns_avail', need.conns_avail, 'conns_need', need.conns, 'app_connections', need.app)
             FROM st, need),
  'checks', (SELECT jsonb_agg(jsonb_build_object('item', item, 'status', status, 'detail', detail, 'fixes', to_jsonb(fixes)) ORDER BY ord) FROM checks),
  'fixes', coalesce((SELECT jsonb_agg(x.sql ORDER BY x.ord, x.i)
                     FROM (SELECT DISTINCT ON (f.sql) f.sql, c.ord, f.i FROM checks c, unnest(c.fixes) WITH ORDINALITY f(sql, i)
                           ORDER BY f.sql, c.ord, f.i) x), '[]'::jsonb),
  'schemas', (SELECT jsonb_agg(jsonb_build_object('schema', n.nspname, 'owner', pg_get_userbyid(n.nspowner), 'acl', n.nspacl::text[]) ORDER BY n.nspname)
              FROM pg_namespace n WHERE n.oid IN (SELECT oid FROM sch) OR n.nspname = 'public'),
  'target_sql', coalesce((SELECT jsonb_agg(g.stmt ORDER BY g.stmt) FROM (
                  SELECT format('GRANT %s ON SCHEMA public TO %s%s', string_agg(DISTINCT a.privilege_type, ', ' ORDER BY a.privilege_type),
                                CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(a.grantee)) END,
                                CASE WHEN a.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END) AS stmt
                  FROM pg_namespace n, aclexplode(coalesce(n.nspacl, acldefault('n', n.nspowner))) a
                  WHERE n.nspname = 'public' AND a.grantee <> n.nspowner
                  GROUP BY a.grantee, a.is_grantable) g), '[]'::jsonb)
) AS pf_report
FROM p
$pf$ AS pf_report_sql
\gset

-- Run the checks.
:pf_srr_sql
\gset pf_ignore_
:pf_report_sql
\gset

\pset format unaligned
\pset tuples_only on
\echo
SELECT format('Neki import source preflight: %s, database %s, as %s, for import login %s and %s target shards',
              :'pf_report'::jsonb ->> 'server_version', current_database(), current_user, :'import_login', :'target_shards');
SELECT format('  [%s] %s: %s', upper(c ->> 'status'), c ->> 'item', c ->> 'detail')
FROM jsonb_array_elements(:'pf_report'::jsonb -> 'checks') WITH ORDINALITY t(c, i) ORDER BY i;

-- attempted: the statements apply=on ran. Whether each took is in the recheck's checks and ready, not here.
\set pf_attempted '[]'
\if :apply
  SELECT (:'pf_report'::jsonb -> 'fixes')::text AS pf_attempted
  \gset
  \echo
  \echo 'Applying, one statement at a time (a failed one is printed with its error, and the rest still run):'
  SELECT coalesce(string_agg('  ' || t.f || ';', E'\n' ORDER BY t.i), '  (nothing to apply)')
  FROM jsonb_array_elements_text(:'pf_report'::jsonb -> 'fixes') WITH ORDINALITY t(f, i);
  -- Through a session setting, so the statement psql echoes on a failure is short.
  SELECT set_config('neki_pf.fixes', (:'pf_report'::jsonb -> 'fixes')::text, false) AS a
  \gset pf_ignore_
  SET default_transaction_read_only = off;
  \set ON_ERROR_STOP off
  \set ECHO errors
  SELECT t.f FROM jsonb_array_elements_text(current_setting('neki_pf.fixes')::jsonb) WITH ORDINALITY t(f, i) ORDER BY t.i
  \gexec
  \set ECHO none
  \set ON_ERROR_STOP on
  SET default_transaction_read_only = on;
  -- Check again.
  :pf_srr_sql
  \gset pf_ignore_
  :pf_report_sql
  \gset
  \echo
  \echo 'After applying:'
  SELECT format('  [%s] %s: %s', upper(c ->> 'status'), c ->> 'item', c ->> 'detail')
  FROM jsonb_array_elements(:'pf_report'::jsonb -> 'checks') WITH ORDINALITY t(c, i) ORDER BY i;
\else
  \echo
  \echo 'Planned changes (run again with -v apply=on to make them):'
  SELECT coalesce(string_agg('  ' || t.f || ';', E'\n' ORDER BY t.i), '  (none)')
  FROM jsonb_array_elements_text(:'pf_report'::jsonb -> 'fixes') WITH ORDINALITY t(f, i);
\endif

\echo
\echo 'Send PlanetScale the line below (it holds settings, role names and ACLs, no data or passwords):'
SELECT 'NEKI_SOURCE_PREFLIGHT_JSON ' || jsonb_set(:'pf_report'::jsonb, '{attempted}', :'pf_attempted'::jsonb)::text;
