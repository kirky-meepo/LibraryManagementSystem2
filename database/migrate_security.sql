-- migrate_security.sql: adds the extra security layer (Step 21) to an EXISTING lms2 database, without rebuilding it.
--
-- WHAT IT DOES: installs pgcrypto in the schema "extensions", adds two tables (user_otps, security_switch) and three
-- settings rows (shift_start, shift_end, shift_days), then re-runs the routine, view, audit and role files, which only
-- use CREATE OR REPLACE and DROP ... IF EXISTS. That adds:
--   * the security routines (authenticate_user, register_user, generate_otp, verify_otp, the row level
--     security helpers) and the row level security policies (04d_security.sql);
--   * the class-document routines: borrow_book, return_book, mark_overdue_transactions, delete_wrong_transaction and
--     view_transactions (04c_5_transaction_pugnaria.sql), fn_delete_book (04c_2_book_surban.sql), fn_delete_fine
--     (04c_6_fine_jaramel.sql);
--   and it RENAMES the table audit_log to audit_logs (the class document's name; the view audit_logs that sat on top
--   of the old table is dropped, and the primary key, the identity sequence and the NOT NULL constraints are renamed too);
--   and it REPLACES the bodies of borrow_book and return_book (same names and arguments; each now does the whole job
--   itself and has the desk-hours check, like the other routines that record loans, returns and fines);
--   and it DROPS nine routines that only passed the call on or had a second name (see the end of this file):
--   fn_issue_book_direct and fn_issue_book_core (merged into borrow_book), fn_return_book (merged into return_book),
--   fn_list_transactions (use view_transactions), sp_mark_overdue (use mark_overdue_transactions), and fn_register_user,
--   fn_authenticate_user, fn_generate_otp and fn_verify_otp (the routines are now called register_user, authenticate_user,
--   generate_otp and verify_otp; a database that had thin wrappers under those names gets the real routine in their place).
-- It also makes an email unique across staff, students and teachers: 04b_auth.sql (re-run below) holds the trigger
-- function fn_member_email_unique and makes the three triggers on staff, student and teacher (01_schema.sql is not re-run).
-- Addresses already shared before the migration stay as they are; only a new or changed email is checked. And 05_roles.sql
-- (re-run below) takes EXECUTE on fn_delete_book, fn_delete_fine and delete_wrong_transaction away from lms_app: no page
-- calls them, and a superuser or lms_owner still runs them.
-- AFTER IT, this branch's site is required: its Issue Book, Mark returned and overdue refresh (and, with the security
-- switches on, its sign-in and sign-up) call the new routines, and the nine routines above are gone, so the older site (main) no longer works on a migrated database: migrate and deploy
-- the new code together.
-- BEFORE IT: close every Query Tool tab on that database in pgAdmin and stop the site; an open transaction there makes
-- the 20 second lock timeout below stop the run. Nothing is changed when that happens: run it again.
-- WHAT IT DOES NOT DO: it never deletes or changes a book, person, loan, fine, message, setting you already have, or a
-- password (yours and the demo accounts keep theirs; the lms_app password is left alone). Run it twice and the second run
-- changes nothing. Everything new is OFF: the site behaves as before until you switch something on (docs/HARDENING.md).
--
-- HOW (from the library2 folder, as the postgres superuser, on the database you want to change):
--   & "C:\Program Files\PostgreSQL\18\bin\psql.exe" -U postgres -h localhost -d lms2 -f database\migrate_security.sql
-- Take a backup first (database/backup.md). Never run reset.ps1 to get these: it rebuilds the database and removes the data.
\set ON_ERROR_STOP on
SET client_min_messages = warning;

-- All or nothing: everything below runs in one transaction, so a failure leaves the database exactly as it was. And a
-- statement that has to wait more than 20 seconds for a lock (the site is busy with a request) stops the run instead
-- of hanging: stop the site or wait a minute, then run it again. It is safe to repeat.
SET lock_timeout = '20s';
BEGIN;

-- audit_log is now audit_logs: one table, no view on top of it. Done first, because the files re-run below use the new
-- name. A database that already has the table audit_logs is left alone (DROP VIEW IF EXISTS would fail on a table, so the
-- view is dropped only when audit_logs really is a view). The rename keeps the old names of the primary key, the
-- identity sequence and the NOT NULL constraints; they get the names a fresh build gives them.
DO $$
DECLARE r record;
BEGIN
  IF (SELECT relkind FROM pg_class WHERE oid = to_regclass('lms.audit_logs')) = 'v' THEN
    DROP VIEW lms.audit_logs;
  END IF;
  ALTER TABLE IF EXISTS lms.audit_log RENAME TO audit_logs;
  ALTER SEQUENCE IF EXISTS lms.audit_log_audit_id_seq RENAME TO audit_logs_audit_id_seq;
  FOR r IN SELECT conname FROM pg_constraint WHERE conrelid = to_regclass('lms.audit_logs') AND conname ~ '(^|_)audit_log(_|$)' LOOP
    EXECUTE format('ALTER TABLE lms.audit_logs RENAME CONSTRAINT %I TO %I', r.conname, regexp_replace(r.conname, 'audit_log(_|$)', 'audit_logs\1'));
  END LOOP;
END $$;

-- pgcrypto, in its own schema.
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

SET search_path = lms, public;

-- The same two tables as 01_schema.sql (a check compares a migrated copy with a fresh build).
CREATE TABLE IF NOT EXISTS user_otps (
  otp_id     bigint GENERATED ALWAYS AS IDENTITY CONSTRAINT pk_user_otps PRIMARY KEY,
  student_id int REFERENCES student (student_id) ON DELETE CASCADE,
  teacher_id int REFERENCES teacher (teacher_id) ON DELETE CASCADE,
  staff_id   int REFERENCES staff (staff_id) ON DELETE CASCADE,
  code_hash  text        NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  used_at    timestamptz,
  tries      int         NOT NULL DEFAULT 0,
  ip         inet,
  CONSTRAINT ck_user_otps_owner  CHECK ((student_id IS NOT NULL)::int + (teacher_id IS NOT NULL)::int + (staff_id IS NOT NULL)::int = 1),
  CONSTRAINT ck_user_otps_expiry CHECK (expires_at > created_at),
  CONSTRAINT ck_user_otps_tries  CHECK (tries >= 0)
);
CREATE INDEX IF NOT EXISTS ix_user_otps_student ON user_otps (student_id, created_at DESC) WHERE student_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS ix_user_otps_teacher ON user_otps (teacher_id, created_at DESC) WHERE teacher_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS ix_user_otps_staff   ON user_otps (staff_id, created_at DESC)   WHERE staff_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS security_switch (
  switch_name text        CONSTRAINT pk_security_switch PRIMARY KEY,
  is_on       boolean     NOT NULL DEFAULT false,
  note        text,
  CONSTRAINT ck_security_switch_name CHECK (switch_name IN ('rls', 'shift'))
);

-- The desk hours, only where they are missing (an admin's own values are kept).
INSERT INTO library_setting (setting_key, setting_value, description) VALUES
  ('shift_start', '08:00',     'Desk hours rule (only when it is switched on): first minute of the day, HH:MM'),
  ('shift_end',   '17:00',     'Desk hours rule: end of the day, HH:MM (24:00 allowed)'),
  ('shift_days',  '1,2,3,4,5', 'Desk hours rule: working days as numbers, 1 = Monday ... 7 = Sunday')
ON CONFLICT (setting_key) DO NOTHING;

-- The routines, views, audit triggers, the extra security layer and the roles, in the same order as a build.
\ir 02_routines.sql
\ir 03_views.sql
\ir 04_audit.sql
\ir 04b_auth.sql
\ir 04c_1_helpers.sql
\ir 04c_2_book_surban.sql
\ir 04c_3_student_teacher_abalde.sql
\ir 04c_4_staff_cafino.sql
\ir 04c_5_transaction_pugnaria.sql
\ir 04c_6_fine_jaramel.sql
\ir 04c_7_revoke_public.sql
\ir 04d_security.sql
\ir 05_roles.sql

-- Routines this version no longer has. They only passed the call on or had a second name, and nothing above refers to
-- them any more (the files re-run above replaced borrow_book and return_book, and 04d_security.sql replaced the wrappers
-- register_user, authenticate_user, generate_otp and verify_otp in place), so they can go. IF EXISTS: a second run finds nothing.
DROP FUNCTION IF EXISTS lms.fn_issue_book_direct(int, int, int, int);
DROP FUNCTION IF EXISTS lms.fn_issue_book_core(int, int, int, int, date);
DROP FUNCTION IF EXISTS lms.fn_return_book(int, int, text, numeric);
DROP FUNCTION IF EXISTS lms.fn_list_transactions(text, text, date, date, int, int, int, int);
DROP PROCEDURE IF EXISTS lms.sp_mark_overdue();
DROP FUNCTION IF EXISTS lms.fn_register_user(text, text, text, text, text, text, text, int, text, text, inet);
DROP FUNCTION IF EXISTS lms.fn_authenticate_user(text, inet, text, text);
DROP FUNCTION IF EXISTS lms.fn_generate_otp(text, int, inet);
DROP FUNCTION IF EXISTS lms.fn_verify_otp(text, int, text, inet);

COMMIT;

\echo 'Done. Both switches are off. Check:'
SELECT format('%s tables, %s policies, switches %s',
              (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'lms' AND c.relkind = 'r'),
              (SELECT count(*) FROM pg_policies WHERE schemaname = 'lms'),
              (SELECT string_agg(switch_name || '=' || CASE WHEN is_on THEN 'on' ELSE 'off' END, ', ' ORDER BY switch_name) FROM lms.security_switch));
