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

-- Refuse early on anything the checks can't work with.
SELECT pg_is_in_recovery() AS pf_standby,
       current_setting('server_version_num')::int < 140000 AS pf_too_old,
       current_setting('server_version_num')::int >= 150000 AS pf_v15,
       NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'import_login') AS pf_no_login,
       NOT (:'target_shards' ~ '^[1-9][0-9]*$' AND :'conns_per_stream' ~ '^[0-9]+$' AND :'sidecar_pool' ~ '^[0-9]+$'
            AND :'app_connections' ~ '^[0-9]*$' AND :'router_privileges' IN ('readwrite', 'read', 'none')) AS pf_bad_args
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
  \echo 'Check the arguments: target_shards, conns_per_stream, sidecar_pool and app_connections are whole numbers; router_privileges is readwrite, read or none.'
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

-- The checks, as one JSON document. Each check: item, status (ok, fix, action, info), detail, and the statements
-- that fix it when this login can run them. Figures marked "observed" were measured on Neki and may change with it.
SELECT $pf$
WITH p AS (
  SELECT r.rolname::text AS il, r.oid AS il_oid, r.rolcanlogin AS il_login, r.rolreplication AS il_repl,
         r.rolsuper AS il_super, r.rolinherit AS il_inherit,
         -- Amazon RDS grants logical replication through membership in rds_replication, not the REPLICATION attribute.
         rds.oid IS NOT NULL AS on_rds,
         coalesce(pg_has_role(r.oid, rds.oid, 'MEMBER'), false) AS il_rds_repl,
         coalesce(pg_has_role(current_user, rds.oid, 'MEMBER WITH ADMIN OPTION'), false) AS me_admin_rds,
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
         me.rolsuper AS me_super, me.rolcreaterole AS me_createrole, me.rolreplication AS me_repl,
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
         p.me_super OR pg_has_role(current_user, o.oid, 'MEMBER WITH ADMIN OPTION') AS can_grant,
         CASE WHEN p.ver < 160000 THEN format('GRANT %I TO %I', o.rolname, p.il)
              WHEN EXISTS (SELECT 1 FROM pg_auth_members m WHERE m.roleid = o.oid AND m.member = p.il_oid)
                THEN format('GRANT %I TO %I WITH INHERIT TRUE', o.rolname, p.il)
              ELSE format('GRANT %I TO %I WITH INHERIT TRUE, SET FALSE', o.rolname, p.il) END AS fix
  FROM rels r JOIN pg_roles o ON o.oid = r.relowner, p
  GROUP BY o.oid, o.rolname, o.rolsuper, p.il_oid, p.il, p.me_super, p.ver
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
-- Before the switch (and after a reverse) the router reaches the source through the external sidecar, which runs
-- SET ROLE <the router client's login> on each source connection. Each such login needs a same-named role here,
-- the import login's SET membership in it, and its own table privileges.
rl AS (
  SELECT u.name, u.o, r.oid AS r_oid, coalesce(r.rolsuper, false) AS r_super,
         CASE WHEN r.oid IS NULL THEN NULL
              WHEN p.ver >= 160000 THEN pg_has_role(p.il_oid, r.oid, 'SET')
              ELSE pg_has_role(p.il_oid, r.oid, 'MEMBER') END AS il_can_set,
         EXISTS (SELECT 1 FROM pg_auth_members m WHERE m.roleid = r.oid AND m.member = p.il_oid) AS member_row,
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
         p.me_super OR (r.oid IS NOT NULL AND pg_has_role(current_user, r.oid, 'MEMBER WITH ADMIN OPTION')) AS can_grant_member,
         p.me_super OR p.me_createrole AS can_create,
         p.me_super OR (pg_has_role(current_user, 'pg_read_all_data', 'MEMBER WITH ADMIN OPTION')
                        AND pg_has_role(current_user, 'pg_write_all_data', 'MEMBER WITH ADMIN OPTION')) AS can_grant_predef,
         p.il, p.rpriv, p.ver
  FROM p CROSS JOIN LATERAL unnest(p.rl) WITH ORDINALITY AS u(name, o) LEFT JOIN pg_roles r ON r.rolname = u.name
),
rl_checks AS (
  SELECT 10 + rl.o AS ord, 'router login ' || rl.name AS item,
         CASE WHEN rl.r_oid IS NULL THEN CASE WHEN rl.can_create AND (rl.rpriv = 'none' OR rl.can_grant_predef) THEN 'fix' ELSE 'action' END
              -- A superuser has every table privilege, but the sidecar's SET ROLE still needs the membership. This
              -- script won't grant it: SET on a superuser role would let the import login act as a superuser.
              WHEN rl.r_super THEN CASE WHEN rl.il_can_set THEN 'ok' ELSE 'action' END
              WHEN NOT rl.il_can_set AND NOT rl.can_grant_member THEN 'action'
              WHEN rl.no_select > 0 OR (rl.rpriv = 'readwrite' AND (rl.no_write > 0 OR rl.no_seq > 0)) THEN 'action'
              WHEN NOT rl.il_can_set THEN 'fix'
              ELSE 'ok' END AS status,
         CASE WHEN rl.r_oid IS NULL THEN
                format('no role %s here; %s', rl.name,
                       CASE WHEN NOT rl.can_create THEN 'you need CREATEROLE to create it'
                            WHEN rl.rpriv <> 'none' AND NOT rl.can_grant_predef
                              THEN 'it can be created, but you lack ADMIN on pg_read_all_data and pg_write_all_data to give it table access'
                            ELSE format('creates it NOLOGIN with %s access and lets %s SET ROLE to it',
                                        CASE rl.rpriv WHEN 'readwrite' THEN 'read and write' WHEN 'read' THEN 'read' ELSE 'no table' END, rl.il) END)
              ELSE format('exists; %s %s SET ROLE to it; of %s tables it lacks SELECT on %s and INSERT/UPDATE/DELETE on %s, and %s of %s sequences%s',
                          rl.il, CASE WHEN rl.il_can_set THEN 'can' ELSE 'cannot' END,
                          rl.n_tables, rl.no_select, rl.no_write, rl.no_seq, rl.n_seqs,
                          CASE WHEN rl.r_super AND NOT rl.il_can_set
                                 THEN format('; %s is a superuser, so letting %s SET ROLE to it would let %s act as one: route that client through a non-superuser login, or run GRANT %I TO %I yourself',
                                             rl.name, rl.il, rl.il, rl.name, rl.il)
                               WHEN NOT rl.il_can_set AND NOT rl.can_grant_member THEN format('; you lack ADMIN on %s to grant it', rl.name)
                               WHEN rl.no_select > 0 OR (rl.rpriv = 'readwrite' AND (rl.no_write > 0 OR rl.no_seq > 0))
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
                           WHEN rl.member_row THEN format('GRANT %I TO %I WITH SET TRUE', rl.name, rl.il)
                           ELSE format('GRANT %I TO %I WITH INHERIT FALSE, SET TRUE', rl.name, rl.il) END]
              ELSE '{}'::text[] END AS fixes
  FROM rl
),
checks AS (
  SELECT 1 AS ord, 'import login' AS item,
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
                                      THEN ARRAY[format('GRANT rds_replication TO %I', p.il)] ELSE '{}'::text[] END
              WHEN p.me_super OR (p.ver >= 160000 AND p.me_createrole AND p.me_repl
                                  AND pg_has_role(current_user, p.il_oid, 'MEMBER WITH ADMIN OPTION'))
                THEN ARRAY[format('ALTER ROLE %I REPLICATION', p.il)]
              ELSE '{}'::text[] END AS fixes
  FROM p
  UNION ALL
  SELECT 2, 'table owners',
         CASE WHEN count(*) = 0 THEN 'action'
              WHEN bool_and(o.reach) THEN 'ok'
              WHEN bool_and(o.reach OR (o.can_grant AND NOT o.owner_super)) THEN 'fix'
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
                                                           ELSE '' END), '; ' ORDER BY o.owner) FILTER (WHERE NOT o.reach) END) END,
         coalesce(array_agg(o.fix ORDER BY o.owner) FILTER (WHERE NOT o.reach AND o.can_grant AND NOT o.owner_super), '{}'::text[])
  FROM own o
  UNION ALL
  SELECT 3, 'wal_level', CASE WHEN st.wal_level = 'logical' THEN 'ok' ELSE 'action' END,
         CASE WHEN st.wal_level = 'logical' THEN 'logical'
              ELSE format('%s: set wal_level = logical (restart)', st.wal_level) END, '{}'::text[]
  FROM st
  UNION ALL
  SELECT 4, 'replication slots',
         CASE WHEN st.max_slots >= need.slots AND st.slots_neki = 0 THEN 'ok' ELSE 'action' END,
         format('max_replication_slots %s, %s in use; a %s-shard import needs %s free, 2 per target shard (observed), so at least %s%s%s',
                st.max_slots, st.slots_all, p.shards, 2 * p.shards, need.slots,
                CASE WHEN st.max_slots >= need.slots THEN '' ELSE ': raise it (restart)' END,
                CASE WHEN st.slots_neki = 0 THEN ''
                     ELSE format('. %s of the slots in use are Neki''s (%s inactive): from an aborted import, drop them (they hold WAL back); from a running one, this preflight is for before an import',
                                 st.slots_neki, st.slots_neki_idle) END), '{}'::text[]
  FROM st, need, p
  UNION ALL
  SELECT 5, 'WAL senders', CASE WHEN st.max_senders >= need.senders THEN 'ok' ELSE 'action' END,
         format('max_wal_senders %s, %s in use; a %s-shard import needs %s free, 2 per target shard (observed), so at least %s%s',
                st.max_senders, st.senders_all, p.shards, 2 * p.shards, need.senders,
                CASE WHEN st.max_senders >= need.senders THEN '' ELSE ': raise it (restart)' END), '{}'::text[]
  FROM st, need, p
  UNION ALL
  SELECT 6, 'connections', CASE WHEN need.conns_avail >= need.conns THEN 'ok' ELSE 'action' END,
         format('max_connections %s, %s after reserved slots; needed about %s: %s per target shard x %s for the replicators and %s for the external sidecar (observed), while traffic is on the source, plus %s application connections (%s)%s',
                st.max_conn, need.conns_avail, need.conns, p.cps, p.shards, p.pool, need.app,
                CASE WHEN p.app IS NULL THEN 'open now; pass -v app_connections=<peak> for the real figure' ELSE 'as given' END,
                CASE WHEN need.conns_avail >= need.conns THEN ''
                     ELSE format(': raise max_connections to at least %s (restart)', need.conns + st.su_res + st.res) END), '{}'::text[]
  FROM st, need, p
  UNION ALL
  SELECT 7, 'reverse replication',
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
  'tool', 'neki-source-preflight', 'tool_version', '2026-11-30',
  'generated_at', now(), 'server_version', current_setting('server_version'),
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
  'fixes', coalesce((SELECT jsonb_agg(f.sql ORDER BY c.ord, f.i) FROM checks c, unnest(c.fixes) WITH ORDINALITY f(sql, i)), '[]'::jsonb),
  'schemas', (SELECT jsonb_agg(jsonb_build_object('schema', n.nspname, 'owner', pg_get_userbyid(n.nspowner), 'acl', n.nspacl::text[]) ORDER BY n.nspname)
              FROM pg_namespace n WHERE n.oid IN (SELECT oid FROM sch) OR n.nspname = 'public'),
  'target_sql', coalesce((SELECT jsonb_agg(g.stmt ORDER BY g.stmt) FROM (
                  SELECT format('GRANT %s ON SCHEMA public TO %s%s', string_agg(a.privilege_type, ', ' ORDER BY a.privilege_type),
                                CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(a.grantee)) END,
                                CASE WHEN bool_or(a.is_grantable) THEN ' WITH GRANT OPTION' ELSE '' END) AS stmt
                  FROM pg_namespace n, aclexplode(coalesce(n.nspacl, acldefault('n', n.nspowner))) a
                  WHERE n.nspname = 'public' AND a.grantee <> n.nspowner
                  GROUP BY a.grantee) g), '[]'::jsonb)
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
  \set ON_ERROR_STOP off
  \set ECHO errors
  SELECT t.f FROM jsonb_array_elements_text(current_setting('neki_pf.fixes')::jsonb) WITH ORDINALITY t(f, i) ORDER BY t.i
  \gexec
  \set ECHO none
  \set ON_ERROR_STOP on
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
