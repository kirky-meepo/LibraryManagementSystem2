-- 04d_security.sql: the extra security layer (docs/HARDENING.md, "Extra security (optional)"). The four security routines carry the
-- names the class document (Doc 2, Database Security) uses: register_user, authenticate_user, generate_otp and verify_otp.
-- The Doc 1 and Doc 3 routines are in the member files: borrow_book, return_book, mark_overdue_transactions,
-- delete_wrong_transaction and view_transactions in 04c_5, fn_delete_book in 04c_2, fn_delete_fine in 04c_6.
--   1. pgcrypto: passwords hashed and checked inside the database (register_user, authenticate_user).
--   2. One-time sign-in codes (OTP): generate_otp, verify_otp.
--   3. Row level security on requests, loans, fines and messages, and a business-hours rule.
-- Everything here is OFF by default: the site keeps working exactly as before until a switch is turned on.
-- Every routine is SECURITY DEFINER, owned by lms_owner (05_roles.sql), with a fixed search_path.
\set ON_ERROR_STOP on
SET search_path = lms, public;
SET client_min_messages = warning;

-- ---------------------------------------------------------------------------
-- 1. pgcrypto
-- ---------------------------------------------------------------------------
-- When these routines run, the typed password is a parameter. On a pooled connection (DB_EMULATE_PREPARES=1) PDO
-- puts it into the SQL text, and PostgreSQL writes that text to the log when a statement FAILS. So the two
-- routines below never raise an error: they catch everything and return a status row instead.

-- bcrypt, cost 12 (the cost PHP's password_hash() uses); gen_salt makes a new random salt on every call.
CREATE OR REPLACE FUNCTION fn_pw_hash(p_password text) RETURNS text
LANGUAGE sql VOLATILE SET search_path = lms, pg_temp AS $$
  SELECT extensions.crypt(p_password, extensions.gen_salt('bf', 12))
$$;

-- Sign in with the password checked by crypt(). Same rules and the same lock-out as the PHP path (fn_login_lookup: 5
-- failed tries lock the email, 20 from one IP address lock the address), and a failed try is written to login_attempt here (a try refused because of the lock-out is not). A success is NOT written here: PHP calls fn_record_login
-- after the person is fully signed in (after the one-time code, when that is on).
-- status: ok | wrong | locked | inactive | error. Always exactly one row, never an error. On error, error_code is the
-- SQLSTATE of what went wrong (five characters, never a password) so the site can log why.
CREATE OR REPLACE FUNCTION authenticate_user(p_email text, p_ip inet, p_kind text, p_password text)
RETURNS TABLE (status text, tries_left int, lock_minutes int, user_type text, user_id int, role text,
               display_name text, must_change_password boolean, error_code text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  -- A real bcrypt hash of a random string nobody knows. An unknown email is checked against it, so it costs the
  -- same time as a known one and the response time does not reveal which emails exist.
  c_dummy constant text := '$2a$12$4Bscr/k52D26fgZGLU7wJO2PuOKHNIOzUvlIZNMjYR7VDgVv/rIuC';
  f      record;
  v_hash   text;
  v_bcrypt boolean;
  v_match  boolean;
  v_ok     boolean;
BEGIN
  BEGIN
    SELECT * INTO f FROM fn_login_lookup(p_email, p_ip, p_kind);
    lock_minutes := f.lock_minutes;
    IF f.locked THEN
      -- Not recorded: a try made while locked must not extend the lock (anyone could keep a victim locked out).
      status := 'locked'; tries_left := 0;
      RETURN NEXT; RETURN;
    END IF;

    -- pgcrypto's crypt() knows $2a$ only. PHP writes $2y$ (and $2b$ exists): the same algorithm, so they are read as
    -- $2a$. Anything that is not bcrypt (Argon2) cannot be checked here and counts as a wrong password.
    -- crypt() always runs, even for an unknown email or an Argon2 hash, so every try costs the same time.
    v_bcrypt := coalesce(f.password_hash ~ '^\$2[aby]\$', false);
    v_hash := CASE WHEN v_bcrypt THEN '$2a$' || substr(f.password_hash, 5) ELSE c_dummy END;
    v_match := extensions.crypt(coalesce(p_password, ''), v_hash) = v_hash;
    v_ok := v_bcrypt AND v_match AND f.user_id IS NOT NULL;
    IF NOT v_ok THEN
      PERFORM fn_record_login(p_email, p_ip, p_kind, false);
      status := 'wrong'; tries_left := greatest(f.tries_left - 1, 0);
      RETURN NEXT; RETURN;
    END IF;
    IF NOT f.is_active THEN
      PERFORM fn_record_login(p_email, p_ip, p_kind, false);
      status := 'inactive'; tries_left := f.tries_left;
      RETURN NEXT; RETURN;
    END IF;

    status := 'ok'; tries_left := f.tries_left; user_type := f.user_type; user_id := f.user_id; role := f.role;
    display_name := f.display_name; must_change_password := f.must_change_password;
    RETURN NEXT; RETURN;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS error_code = RETURNED_SQLSTATE;
    status := 'error'; tries_left := NULL; lock_minutes := NULL; user_type := NULL; user_id := NULL; role := NULL;
    display_name := NULL; must_change_password := NULL;
    RETURN NEXT; RETURN;
  END;
END $$;

-- Sign up with the password hashed by crypt(). The rules are fn_register_member's (one email per person, never
-- staff, 5 sign-ups an hour per IP) plus the password length. status: ok | rule (message says what to fix) | error.
CREATE OR REPLACE FUNCTION register_user(
  p_user_type text, p_first_name text, p_middle_name text, p_last_name text, p_email text, p_password text,
  p_course text, p_year_level int, p_department text, p_contact_number text, p_ip inet)
RETURNS TABLE (status text, user_id int, message text, error_code text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
BEGIN
  BEGIN
    IF p_password IS NULL OR length(p_password) < 8 OR length(p_password) > 200 THEN
      status := 'rule'; user_id := NULL; message := 'Use 8 to 200 characters for the password.';
      RETURN NEXT; RETURN;
    END IF;
    user_id := fn_register_member(p_user_type, p_first_name, p_middle_name, p_last_name, p_email,
                                  fn_pw_hash(p_password), p_course, p_year_level, p_department, p_contact_number, p_ip);
    status := 'ok'; message := NULL;
    RETURN NEXT; RETURN;
  EXCEPTION
    WHEN SQLSTATE 'LM001' OR SQLSTATE 'LM002' OR SQLSTATE 'LM003' OR SQLSTATE 'LM004' THEN
      GET STACKED DIAGNOSTICS message = MESSAGE_TEXT;
      status := 'rule'; user_id := NULL;
      RETURN NEXT; RETURN;
    WHEN unique_violation THEN
      status := 'rule'; user_id := NULL; message := 'That email already has an account. Sign in, or use Forgot your password.';
      RETURN NEXT; RETURN;
    WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS error_code = RETURNED_SQLSTATE;
      status := 'error'; user_id := NULL; message := 'The account could not be created. Please try again.';
      RETURN NEXT; RETURN;
  END;
END $$;

-- Nobody but the roles granted in 05_roles.sql may run these.
REVOKE ALL ON FUNCTION fn_pw_hash(text), authenticate_user(text, inet, text, text),
  register_user(text, text, text, text, text, text, text, int, text, text, inet)
  FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- 2. One-time codes (OTP) for sign-in
-- ---------------------------------------------------------------------------
-- After the password is right, the site emails a 6-digit code and waits for it before the person is signed in.
-- Only a bcrypt hash of the code is stored (user_otps.code_hash). A code works once, for 10 minutes, with 5 tries;
-- making a new code cancels the older ones; at most 5 codes an hour per account. The site decides who needs a code
-- (OTP_LOGIN in .env: off, staff or all) and sends the email; PHP never keeps a code.

-- Make a code for one account. status: ok (code, to_email, to_name and valid_until are filled) | none (no active
-- account) | limit (5 codes in the last hour) | error. Never raises.
CREATE OR REPLACE FUNCTION generate_otp(p_user_type text, p_user_id int, p_ip inet)
RETURNS TABLE (status text, code text, to_email text, to_name text, valid_until timestamptz, error_code text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  c_minutes  constant int := 10;
  c_per_hour constant int := 5;
  v_acct  record;
  v_code  text;
  v_count int;
BEGIN
  BEGIN
    SELECT a.email, a.first_name, a.is_active INTO v_acct FROM fn_auth_account(p_user_type, p_user_id) a;
    IF v_acct.email IS NULL OR NOT v_acct.is_active THEN
      status := 'none'; RETURN NEXT; RETURN;
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('otp:' || p_user_type || ':' || p_user_id));
    SELECT count(*) INTO v_count FROM user_otps o
     WHERE p_user_id = CASE p_user_type WHEN 'student' THEN o.student_id WHEN 'teacher' THEN o.teacher_id ELSE o.staff_id END
       AND o.created_at > now() - interval '1 hour';
    IF v_count >= c_per_hour THEN
      status := 'limit'; RETURN NEXT; RETURN;
    END IF;

    -- Older codes of this account stop working, and rows older than a day are removed.
    UPDATE user_otps o SET used_at = now()
     WHERE o.used_at IS NULL
       AND p_user_id = CASE p_user_type WHEN 'student' THEN o.student_id WHEN 'teacher' THEN o.teacher_id ELSE o.staff_id END;
    DELETE FROM user_otps o WHERE o.created_at < now() - interval '1 day';

    -- 56 random bits from the system's strong generator (never random()), reduced to 6 digits.
    v_code := lpad((('x' || encode(extensions.gen_random_bytes(7), 'hex'))::bit(56)::bigint % 1000000)::text, 6, '0');
    INSERT INTO user_otps (student_id, teacher_id, staff_id, code_hash, expires_at, ip)
    VALUES (CASE WHEN p_user_type = 'student' THEN p_user_id END, CASE WHEN p_user_type = 'teacher' THEN p_user_id END,
            CASE WHEN p_user_type = 'staff' THEN p_user_id END,
            extensions.crypt(v_code, extensions.gen_salt('bf', 10)), now() + make_interval(mins => c_minutes), p_ip)
    RETURNING user_otps.expires_at INTO valid_until;
    INSERT INTO audit_logs (actor_type, actor_id, action, table_name, record_id, detail)
    VALUES (p_user_type, p_user_id, 'otp_sent', p_user_type, p_user_id::text, jsonb_build_object('ip', host(p_ip)));

    status := 'ok'; code := v_code; to_email := v_acct.email; to_name := v_acct.first_name;
    RETURN NEXT; RETURN;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS error_code = RETURNED_SQLSTATE;
    status := 'error'; code := NULL; to_email := NULL; to_name := NULL; valid_until := NULL;
    RETURN NEXT; RETURN;
  END;
END $$;

-- Check a typed code. status: ok | wrong (tries_left says how many tries remain) | locked (5 wrong tries; the code is
-- cancelled) | expired (no open code: it ran out, was used, or was replaced) | error. Never raises, because the code
-- is a parameter and a failed statement is logged with its text.
CREATE OR REPLACE FUNCTION verify_otp(p_user_type text, p_user_id int, p_code text, p_ip inet)
RETURNS TABLE (status text, tries_left int, error_code text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  c_max_tries constant int := 5;
  o       record;
  v_tries int;
BEGIN
  BEGIN
    SELECT u.otp_id, u.code_hash, u.tries INTO o FROM user_otps u
     WHERE p_user_id = CASE p_user_type WHEN 'student' THEN u.student_id WHEN 'teacher' THEN u.teacher_id ELSE u.staff_id END
       AND u.used_at IS NULL AND u.expires_at > now()
     ORDER BY u.created_at DESC, u.otp_id DESC LIMIT 1 FOR UPDATE;
    IF o.otp_id IS NULL THEN
      status := 'expired'; tries_left := 0; RETURN NEXT; RETURN;
    END IF;

    v_tries := o.tries + 1;
    IF extensions.crypt(regexp_replace(coalesce(p_code, ''), '\s', '', 'g'), o.code_hash) = o.code_hash THEN
      UPDATE user_otps u SET tries = v_tries, used_at = now() WHERE u.otp_id = o.otp_id;
      INSERT INTO audit_logs (actor_type, actor_id, action, table_name, record_id, detail)
      VALUES (p_user_type, p_user_id, 'otp_verified', p_user_type, p_user_id::text, jsonb_build_object('ip', host(p_ip)));
      status := 'ok'; tries_left := c_max_tries - v_tries;
      RETURN NEXT; RETURN;
    END IF;

    UPDATE user_otps u SET tries = v_tries, used_at = CASE WHEN v_tries >= c_max_tries THEN now() END WHERE u.otp_id = o.otp_id;
    INSERT INTO audit_logs (actor_type, actor_id, action, table_name, record_id, detail)
    VALUES (p_user_type, p_user_id, 'otp_failed', p_user_type, p_user_id::text,
            jsonb_build_object('ip', host(p_ip), 'tries', v_tries));
    status := CASE WHEN v_tries >= c_max_tries THEN 'locked' ELSE 'wrong' END;
    tries_left := greatest(c_max_tries - v_tries, 0);
    RETURN NEXT; RETURN;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS error_code = RETURNED_SQLSTATE;
    status := 'error'; tries_left := NULL;
    RETURN NEXT; RETURN;
  END;
END $$;

REVOKE ALL ON FUNCTION generate_otp(text, int, inet), verify_otp(text, int, text, inet) FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- 3. Row level security (RLS) and the business-hours rule
-- ---------------------------------------------------------------------------
-- Two switches in security_switch, both OFF after a build. While they are off, every policy below says yes and the
-- library behaves exactly as before. Only the database administrator flips them (UPDATE security_switch ...,
-- docs/HARDENING.md): lms_app has no access to that table, so a hacked page cannot flip the rls or shift switches.
-- It can still change the desk hours: lms_app may UPDATE library_setting.setting_value (the Settings page does), which
-- includes shift_start, shift_end and shift_days.
--
--   rls    A student or teacher sees and writes only the rows of their own requests, loans, fines and messages.
--          Staff and the system see everything. Nobody known (no actor) sees nothing.
--   shift  Loans, returns and fines are recorded only during the desk hours (the shift_* settings, Manila time).
--          Admins and the system are exempt.
--
-- Who is acting comes from the same two settings the audit trigger uses (app.actor_type, app.actor_id). PHP sets them
-- in db_tx() for every write; for reads, DB_SET_ACTOR=1 sets them once per request (src/db.php).
-- The tables are FORCEd: the owner (lms_owner), who runs every SECURITY DEFINER routine and every view, is subject
-- to the policies too. Without FORCE the policies would never apply to anything the site does.
--
-- What this is NOT: lms_app can set the two actor settings itself, so RLS protects against a page that forgets a
-- WHERE (it cannot show another member's rows), not against someone who holds the lms_app password.

INSERT INTO security_switch (switch_name, is_on, note) VALUES
  ('rls',   false, 'Row level security: a student or teacher sees only their own requests, loans, fines and messages'),
  ('shift', false, 'Business hours: loans, returns and fines are recorded only during the desk hours (admins excepted)')
ON CONFLICT (switch_name) DO NOTHING;

-- Flipping a switch is audited (who is whatever the connection says; an administrator in psql shows as the system).
DROP TRIGGER IF EXISTS trg_audit_security_switch ON security_switch;
CREATE TRIGGER trg_audit_security_switch AFTER INSERT OR UPDATE OR DELETE ON security_switch
  FOR EACH ROW EXECUTE FUNCTION fn_audit('switch_name');

-- The two actor settings, read the same way everywhere.
CREATE OR REPLACE FUNCTION fn_actor_type() RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT nullif(current_setting('app.actor_type', true), '')
$$;
CREATE OR REPLACE FUNCTION fn_actor_id() RETURNS int
LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN current_setting('app.actor_id', true) ~ '^\d{1,9}$' THEN current_setting('app.actor_id', true)::int END
$$;

CREATE OR REPLACE FUNCTION fn_switch_on(p_name text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT coalesce((SELECT s.is_on FROM security_switch s WHERE s.switch_name = p_name), false)
$$;

-- What the site shows on the Settings page: which switches are on (read only).
CREATE OR REPLACE FUNCTION fn_security_status() RETURNS TABLE (switch_name text, is_on boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT s.switch_name::text, s.is_on FROM security_switch s ORDER BY s.switch_name
$$;

DROP POLICY IF EXISTS rls_borrower ON book_request;
DROP POLICY IF EXISTS rls_borrower ON transaction;
DROP POLICY IF EXISTS rls_borrower ON fine;
DROP POLICY IF EXISTS rls_borrower ON message;
DROP POLICY IF EXISTS shift_insert ON transaction;
DROP POLICY IF EXISTS shift_update ON transaction;
DROP POLICY IF EXISTS shift_insert ON fine;
DROP POLICY IF EXISTS shift_update ON fine;

-- The policies. Every function call is wrapped in (SELECT ...): PostgreSQL then runs it once per statement instead
-- of once per row. (Measured on 300,000 loans: a per-row function call made a plain count(*) about 80 times slower
-- even with the switch off.) The switch comes first, so with it off nothing else is looked at. The reporting role
-- (lms_report) only reads, through views, and stays staff-like for reading.
-- A student or teacher matches only rows with their own id; with nobody known the comparison is NULL and matches nothing.
ALTER TABLE book_request ENABLE ROW LEVEL SECURITY;
ALTER TABLE book_request FORCE ROW LEVEL SECURITY;
CREATE POLICY rls_borrower ON book_request
  USING ((SELECT NOT fn_switch_on('rls')) OR (SELECT pg_has_role(current_user, 'lms_report', 'USAGE'))
         OR (SELECT coalesce(fn_actor_type() IN ('staff', 'system'), false))
         OR student_id = (SELECT CASE WHEN fn_actor_type() = 'student' THEN fn_actor_id() END)
         OR teacher_id = (SELECT CASE WHEN fn_actor_type() = 'teacher' THEN fn_actor_id() END))
  WITH CHECK ((SELECT NOT fn_switch_on('rls'))
         OR (SELECT coalesce(fn_actor_type() IN ('staff', 'system'), false))
         OR student_id = (SELECT CASE WHEN fn_actor_type() = 'student' THEN fn_actor_id() END)
         OR teacher_id = (SELECT CASE WHEN fn_actor_type() = 'teacher' THEN fn_actor_id() END));

ALTER TABLE transaction ENABLE ROW LEVEL SECURITY;
ALTER TABLE transaction FORCE ROW LEVEL SECURITY;
CREATE POLICY rls_borrower ON transaction
  USING ((SELECT NOT fn_switch_on('rls')) OR (SELECT pg_has_role(current_user, 'lms_report', 'USAGE'))
         OR (SELECT coalesce(fn_actor_type() IN ('staff', 'system'), false))
         OR student_id = (SELECT CASE WHEN fn_actor_type() = 'student' THEN fn_actor_id() END)
         OR teacher_id = (SELECT CASE WHEN fn_actor_type() = 'teacher' THEN fn_actor_id() END))
  WITH CHECK ((SELECT NOT fn_switch_on('rls'))
         OR (SELECT coalesce(fn_actor_type() IN ('staff', 'system'), false))
         OR student_id = (SELECT CASE WHEN fn_actor_type() = 'student' THEN fn_actor_id() END)
         OR teacher_id = (SELECT CASE WHEN fn_actor_type() = 'teacher' THEN fn_actor_id() END));

-- A fine belongs to whoever borrowed the book. (The loan lookup is itself filtered by the policy above.)
ALTER TABLE fine ENABLE ROW LEVEL SECURITY;
ALTER TABLE fine FORCE ROW LEVEL SECURITY;
CREATE POLICY rls_borrower ON fine
  USING ((SELECT NOT fn_switch_on('rls')) OR (SELECT pg_has_role(current_user, 'lms_report', 'USAGE'))
         OR (SELECT coalesce(fn_actor_type() IN ('staff', 'system'), false))
         OR EXISTS (SELECT 1 FROM transaction t WHERE t.transaction_id = fine.transaction_id))
  WITH CHECK ((SELECT NOT fn_switch_on('rls'))
         OR (SELECT coalesce(fn_actor_type() IN ('staff', 'system'), false))
         OR EXISTS (SELECT 1 FROM transaction t WHERE t.transaction_id = fine.transaction_id));

ALTER TABLE message ENABLE ROW LEVEL SECURITY;
ALTER TABLE message FORCE ROW LEVEL SECURITY;
CREATE POLICY rls_borrower ON message
  USING ((SELECT NOT fn_switch_on('rls')) OR (SELECT pg_has_role(current_user, 'lms_report', 'USAGE'))
         OR (SELECT coalesce(fn_actor_type() IN ('staff', 'system'), false))
         OR recipient_student_id = (SELECT CASE WHEN fn_actor_type() = 'student' THEN fn_actor_id() END)
         OR recipient_teacher_id = (SELECT CASE WHEN fn_actor_type() = 'teacher' THEN fn_actor_id() END))
  WITH CHECK ((SELECT NOT fn_switch_on('rls'))
         OR (SELECT coalesce(fn_actor_type() IN ('staff', 'system'), false))
         OR recipient_student_id = (SELECT CASE WHEN fn_actor_type() = 'student' THEN fn_actor_id() END)
         OR recipient_teacher_id = (SELECT CASE WHEN fn_actor_type() = 'teacher' THEN fn_actor_id() END));

-- Desk hours. The settings are structured on purpose (library_hours is free text for people): shift_start and
-- shift_end as HH:MM (24:00 allowed for the end), shift_days as ISO weekday numbers (1 = Monday ... 7 = Sunday).
-- A missing or malformed setting falls back to 08:00-17:00 Monday to Friday.
CREATE OR REPLACE FUNCTION fn_within_shift() RETURNS boolean
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  v_now   timestamp := now() AT TIME ZONE 'Asia/Manila';
  v_start time := '08:00';
  v_end   time := '17:00';
  v_days  int[] := ARRAY[1, 2, 3, 4, 5];
BEGIN
  BEGIN
    v_start := coalesce(nullif(btrim(fn_setting('shift_start')), ''), '08:00')::time;
    v_end   := coalesce(nullif(btrim(fn_setting('shift_end')), ''), '17:00')::time;
    v_days  := string_to_array(coalesce(nullif(btrim(fn_setting('shift_days')), ''), '1,2,3,4,5'), ',')::int[];
  EXCEPTION WHEN OTHERS THEN
    v_start := '08:00'; v_end := '17:00'; v_days := ARRAY[1, 2, 3, 4, 5];
  END;
  RETURN extract(isodow FROM v_now)::int = ANY (v_days) AND v_now::time >= v_start AND v_now::time < v_end;
END $$;

-- Is this person allowed to record loans, returns and fines right now? Yes when the rule is off, for the system,
-- for an active admin, and for anyone during the desk hours.
CREATE OR REPLACE FUNCTION fn_shift_ok() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT NOT fn_switch_on('shift')
      OR coalesce(fn_actor_type() = 'system', false)
      OR (fn_actor_type() = 'staff' AND EXISTS (SELECT 1 FROM staff s WHERE s.staff_id = fn_actor_id() AND s.position = 'admin' AND s.is_active))
      OR fn_within_shift()
$$;

-- The friendly version for the routines (fn_issue_book, return_book, fn_pay_fine, ...): a rule error that says
-- what is wrong, before the policy below would refuse the row with a generic message.
CREATE OR REPLACE FUNCTION fn_check_shift(p_staff_id int) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  v_days text;
BEGIN
  -- The system (the actor, not the id) is exempt, as in fn_shift_ok.
  IF NOT fn_switch_on('shift') OR fn_within_shift() OR coalesce(fn_actor_type() = 'system', false)
     OR EXISTS (SELECT 1 FROM staff s WHERE s.staff_id = p_staff_id AND s.position = 'admin' AND s.is_active) THEN
    RETURN;
  END IF;
  SELECT string_agg((ARRAY['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'])[d], ', ' ORDER BY d) INTO v_days
    FROM unnest(CASE WHEN fn_setting('shift_days') ~ '^[1-7](,[1-7])*$' THEN string_to_array(fn_setting('shift_days'), ',')::int[]
                     ELSE ARRAY[1, 2, 3, 4, 5] END) AS d;
  PERFORM fn_rule(format('The desk is closed right now. Loans, returns and fines can only be recorded during desk hours (%s, %s to %s). An admin can still do it.',
                         v_days, coalesce(fn_setting('shift_start'), '08:00'), coalesce(fn_setting('shift_end'), '17:00')), 'LM004');
END $$;

-- RESTRICTIVE policies are ANDed with the borrower policy above. Only writes: members must still read their own loans at night.
CREATE POLICY shift_insert ON transaction AS RESTRICTIVE FOR INSERT WITH CHECK ((SELECT fn_shift_ok()));
CREATE POLICY shift_update ON transaction AS RESTRICTIVE FOR UPDATE USING (true) WITH CHECK ((SELECT fn_shift_ok()));
CREATE POLICY shift_insert ON fine AS RESTRICTIVE FOR INSERT WITH CHECK ((SELECT fn_shift_ok()));
CREATE POLICY shift_update ON fine AS RESTRICTIVE FOR UPDATE USING (true) WITH CHECK ((SELECT fn_shift_ok()));

REVOKE ALL ON FUNCTION fn_actor_type(), fn_actor_id(), fn_switch_on(text), fn_security_status(),
  fn_within_shift(), fn_shift_ok(), fn_check_shift(int)
  FROM PUBLIC;
