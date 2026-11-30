-- A source for testing source-preflight.sql (PostgreSQL 16+). Run as a superuser on a throwaway server.
-- dbadmin plays a managed platform's admin role (not a superuser); cust_admin is the customer's admin login,
-- inheriting it. The import login inherits dbadmin, so it reaches app_owner but not jobs_owner, which dbadmin
-- holds WITH ADMIN only: membership without inheritance, which grants no ownership privileges.
CREATE ROLE dbadmin NOLOGIN CREATEROLE REPLICATION;
CREATE ROLE app_owner NOLOGIN;
CREATE ROLE jobs_owner NOLOGIN;
CREATE ROLE readonly NOLOGIN;
CREATE ROLE worker NOLOGIN;
GRANT app_owner TO dbadmin WITH ADMIN TRUE, INHERIT TRUE, SET TRUE;
GRANT jobs_owner TO dbadmin WITH ADMIN TRUE, INHERIT FALSE, SET FALSE;
GRANT pg_read_all_data, pg_write_all_data TO dbadmin WITH ADMIN TRUE;
GRANT SET ON PARAMETER session_replication_role TO dbadmin WITH GRANT OPTION;
CREATE ROLE cust_admin LOGIN PASSWORD 'pftest' CREATEROLE REPLICATION;
GRANT dbadmin TO cust_admin WITH INHERIT TRUE;
CREATE ROLE pscale_api_import LOGIN PASSWORD 'pftest';
GRANT dbadmin TO pscale_api_import WITH INHERIT TRUE;
-- Router logins: app_user has every privilege (dbadmin has no ADMIN on it), reporting reads only, su_app is a superuser.
CREATE ROLE app_user LOGIN PASSWORD 'pftest';
CREATE ROLE reporting LOGIN PASSWORD 'pftest';
CREATE ROLE su_app LOGIN SUPERUSER PASSWORD 'pftest';
CREATE DATABASE appdb;
\c appdb
CREATE SCHEMA jobs AUTHORIZATION jobs_owner;
CREATE TABLE public.users (id bigint PRIMARY KEY, instance_id text NOT NULL);
CREATE TABLE public.sessions (id text PRIMARY KEY, instance_id text);
CREATE SEQUENCE public.events_seq;
CREATE TABLE jobs.queue (id bigserial PRIMARY KEY, payload jsonb);
ALTER TABLE public.users OWNER TO app_owner;
ALTER TABLE public.sessions OWNER TO app_owner;
ALTER SEQUENCE public.events_seq OWNER TO app_owner;
ALTER TABLE jobs.queue OWNER TO jobs_owner;
GRANT USAGE ON SCHEMA jobs TO app_user;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public, jobs TO app_user;
GRANT USAGE, SELECT, UPDATE ON ALL SEQUENCES IN SCHEMA public, jobs TO app_user;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO reporting;
GRANT USAGE ON SCHEMA public TO readonly;
GRANT USAGE, CREATE ON SCHEMA public TO worker;
GRANT CREATE ON SCHEMA public TO app_owner;
CREATE EXTENSION pg_trgm;
