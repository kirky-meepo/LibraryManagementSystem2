-- 04c_4_staff_cafino.sql: STAFF, owned by Khem Cafino (PC318 Group 7). Table: staff.
--   Create  fn_create_staff          Manage Users, Add user (admin)   public/api/user_save.php:52
--   Read    fn_list_staff            Manage Users, Staff              public/librarian/users.php:52
--           fn_get_staff             Profile, every staff page        public/librarian/profile.php:8, src/auth.php:141
--   Update  fn_update_staff          Edit staff (admin)               public/api/user_save.php:61 and :75
--           fn_update_my_profile     Profile and My Profile           public/librarian/profile.php:33, public/member/profile.php:51
--   Delete  fn_delete_user (02_routines.sql), admin only, never yourself
-- Checks it uses: fn_check_person (04c_1_helpers.sql).
-- Read only, to try in pgAdmin:   SELECT * FROM lms.fn_list_staff(NULL, NULL, 10, 0);
-- How it runs: reset.ps1 loads every database/0*.sql in file-name order (this one after 04b_auth.sql, before 04d_security.sql).
-- In pgAdmin, connected to the built database, the whole file can be run again: it only uses CREATE OR REPLACE.
-- Path of every call: page (button) -> PHP file -> one prepared statement inside tx() (src/auth.php, db_tx() in src/db.php sets
-- app.actor_type and app.actor_id) -> the routine below -> the table and a row in audit_logs. Line numbers are from this build.

SET search_path = lms, public;
SET client_min_messages = warning;

-- Manage Users, Add staff: admin only. Temporary password, changed at the first sign-in.
CREATE OR REPLACE FUNCTION fn_create_staff(p_first_name text, p_middle_name text, p_last_name text, p_email text,
                                           p_password_hash text, p_position text, p_contact_number text,
                                           p_acting_staff_id int, p_date_hired date DEFAULT NULL)
RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE v_email text := lower(btrim(coalesce(p_email, ''))); v_id int;
BEGIN
  PERFORM fn_check_staff(p_acting_staff_id, true);
  PERFORM fn_check_person(p_first_name, p_middle_name, p_last_name, v_email, p_contact_number);
  IF p_position IS NULL OR p_position NOT IN ('librarian', 'admin') THEN PERFORM fn_rule('Choose Librarian or Admin.'); END IF;
  IF p_date_hired > current_date THEN PERFORM fn_rule('Choose a date that is not in the future.'); END IF;
  PERFORM fn_auth_check_hash(p_password_hash);
  IF EXISTS (SELECT 1 FROM staff s WHERE s.email = v_email) THEN
    PERFORM fn_rule('Another staff member already uses this email.');
  END IF;
  INSERT INTO staff (first_name, middle_name, last_name, email, password_hash, position, contact_number, date_hired, must_change_password)
  VALUES (btrim(p_first_name), nullif(btrim(coalesce(p_middle_name, '')), ''), btrim(p_last_name), v_email, p_password_hash,
          p_position, nullif(btrim(coalesce(p_contact_number, '')), ''), p_date_hired, true)
  RETURNING staff_id INTO v_id;
  RETURN v_id;
END $$;

-- Manage Users, Edit staff: admin only. The last active admin cannot become a librarian.
CREATE OR REPLACE FUNCTION fn_update_staff(p_staff_id int, p_first_name text, p_middle_name text, p_last_name text,
                                           p_email text, p_position text, p_contact_number text, p_date_hired date,
                                           p_acting_staff_id int)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE v_email text := lower(btrim(coalesce(p_email, ''))); v_old text; v_name text;
BEGIN
  PERFORM fn_check_staff(p_acting_staff_id, true);
  -- Lock the active admins first (always in id order, before the person's own row), so two admins demoting or
  -- removing each other at the same moment cannot both pass the "last active admin" check below.
  PERFORM s.staff_id FROM staff s WHERE s.position = 'admin' AND s.is_active ORDER BY s.staff_id FOR UPDATE;
  SELECT s.position, s.first_name || ' ' || s.last_name INTO v_old, v_name FROM staff s WHERE s.staff_id = p_staff_id FOR UPDATE;
  IF v_old IS NULL THEN PERFORM fn_rule('That account no longer exists. Reload the page.', 'LM002'); END IF;
  PERFORM fn_check_person(p_first_name, p_middle_name, p_last_name, v_email, p_contact_number);
  IF p_position IS NULL OR p_position NOT IN ('librarian', 'admin') THEN PERFORM fn_rule('Choose Librarian or Admin.'); END IF;
  IF p_date_hired > current_date THEN PERFORM fn_rule('Choose a date that is not in the future.'); END IF;
  IF v_old = 'admin' AND p_position <> 'admin'
     AND NOT EXISTS (SELECT 1 FROM staff s WHERE s.position = 'admin' AND s.is_active AND s.staff_id <> p_staff_id) THEN
    PERFORM fn_rule(format('%s is the last active admin. Make another admin first.', v_name));
  END IF;
  IF EXISTS (SELECT 1 FROM staff s WHERE s.email = v_email AND s.staff_id <> p_staff_id) THEN
    PERFORM fn_rule('Another staff member already uses this email.');
  END IF;
  UPDATE staff s
     SET first_name = btrim(p_first_name), middle_name = nullif(btrim(coalesce(p_middle_name, '')), ''), last_name = btrim(p_last_name),
         email = v_email, position = p_position, contact_number = nullif(btrim(coalesce(p_contact_number, '')), ''),
         date_hired = p_date_hired
   WHERE s.staff_id = p_staff_id;
END $$;

-- Profile and My Profile: your own name and contact number, and (members) your email. NULL email keeps it.
-- The transaction's actor must be this account. PHP checks the current password before an email change.
CREATE OR REPLACE FUNCTION fn_update_my_profile(p_user_type text, p_user_id int, p_first_name text, p_middle_name text,
                                                p_last_name text, p_contact_number text, p_email text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  v_actor_type text := nullif(current_setting('app.actor_type', true), '');
  v_actor_id   text := nullif(current_setting('app.actor_id', true), '');
  v_email      text := lower(btrim(p_email));
  v_rows       int;
BEGIN
  IF v_actor_type IS DISTINCT FROM p_user_type OR v_actor_id IS DISTINCT FROM p_user_id::text THEN
    PERFORM fn_rule('You can only change your own details here.', 'LM004');
  END IF;
  PERFORM fn_check_person(p_first_name, p_middle_name, p_last_name, v_email, p_contact_number);
  IF p_user_type = 'staff' THEN
    IF v_email IS NOT NULL THEN PERFORM fn_rule('An admin changes staff emails in Manage Users.', 'LM004'); END IF;
    UPDATE staff s SET first_name = btrim(p_first_name), middle_name = nullif(btrim(coalesce(p_middle_name, '')), ''),
           last_name = btrim(p_last_name), contact_number = nullif(btrim(coalesce(p_contact_number, '')), '')
     WHERE s.staff_id = p_user_id;
  ELSIF p_user_type = 'student' THEN
    IF v_email IS NOT NULL AND EXISTS (SELECT 1 FROM student s WHERE s.email = v_email AND s.student_id <> p_user_id) THEN
      PERFORM fn_rule('Someone else already uses this email.');
    END IF;
    UPDATE student s SET first_name = btrim(p_first_name), middle_name = nullif(btrim(coalesce(p_middle_name, '')), ''),
           last_name = btrim(p_last_name), contact_number = nullif(btrim(coalesce(p_contact_number, '')), ''),
           email = coalesce(v_email, s.email)
     WHERE s.student_id = p_user_id;
  ELSIF p_user_type = 'teacher' THEN
    IF v_email IS NOT NULL AND EXISTS (SELECT 1 FROM teacher t WHERE t.email = v_email AND t.teacher_id <> p_user_id) THEN
      PERFORM fn_rule('Someone else already uses this email.');
    END IF;
    UPDATE teacher t SET first_name = btrim(p_first_name), middle_name = nullif(btrim(coalesce(p_middle_name, '')), ''),
           last_name = btrim(p_last_name), contact_number = nullif(btrim(coalesce(p_contact_number, '')), ''),
           email = coalesce(v_email, t.email)
     WHERE t.teacher_id = p_user_id;
  ELSE
    PERFORM fn_rule('Unknown account type.', 'LM004');
  END IF;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows = 0 THEN PERFORM fn_rule('That account no longer exists. Sign in again.', 'LM002'); END IF;
END $$;

CREATE OR REPLACE FUNCTION fn_list_staff(p_search text DEFAULT NULL, p_active boolean DEFAULT NULL,
                                         p_limit int DEFAULT 25, p_offset int DEFAULT 0)
RETURNS TABLE (user_type text, user_id int, full_name text, email text, contact_number text, detail text, is_active boolean,
               joined_on date, first_name text, middle_name text, last_name text, course text, year_level smallint,
               department text, "position" text, must_change_password boolean, has_history boolean, is_signed_in boolean, last_seen timestamptz, total_count bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT u.user_type, u.user_id, u.full_name::text, u.email::text, u.contact_number::text, u.detail::text, u.is_active,
         u.joined_on, u.first_name::text, u.middle_name::text, u.last_name::text, u.course::text, u.year_level,
         u.department::text, u.position::text, u.must_change_password, u.has_history, u.is_signed_in, u.last_seen, count(*) OVER ()
    FROM v_user_directory u
   WHERE u.user_type = 'staff'
     AND (p_active IS NULL OR u.is_active = p_active)
     AND (coalesce(btrim(p_search), '') = '' OR u.full_name ILIKE fn_like(btrim(p_search)) OR u.email ILIKE fn_like(btrim(p_search))
          OR concat_ws(' ', u.first_name, u.middle_name, u.last_name) ILIKE fn_like(btrim(p_search)))
   ORDER BY u.is_active DESC, u.last_name, u.first_name, u.user_id
   LIMIT fn_page_limit(p_limit) OFFSET fn_page_offset(p_offset)
$$;

CREATE OR REPLACE FUNCTION fn_get_staff(p_staff_id int)
RETURNS TABLE (staff_id int, first_name text, middle_name text, last_name text, email text, "position" text,
               contact_number text, date_hired date, is_active boolean, must_change_password boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT s.staff_id, s.first_name::text, s.middle_name::text, s.last_name::text, s.email::text, s.position::text,
         s.contact_number::text, s.date_hired, s.is_active, s.must_change_password
    FROM staff s WHERE s.staff_id = p_staff_id
$$;
