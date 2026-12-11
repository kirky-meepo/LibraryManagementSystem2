-- 04c_3_student_teacher_abalde.sql: STUDENT and TEACHER, owned by Beverly Kate Abalde (PC318 Group 7). Tables: student, teacher.
--   Create  fn_create_student, fn_create_teacher   Manage Users, Add user   public/api/user_save.php:48 and :50
--   Read    fn_list_students, fn_list_teachers      Manage Users            public/librarian/users.php:52
--           fn_get_student, fn_get_teacher          My Profile, sign-in     public/member/profile.php:9, src/auth.php:143 and :145
--           fn_list_courses, fn_list_departments   the filters             public/librarian/users.php:63 and :64
--   Update  fn_update_student, fn_update_teacher    Edit user               public/api/user_save.php:57 and :59
--           (fn_update_my_profile, your own details, is in 04c_4_staff_cafino.sql)
--   Delete  fn_delete_user (02_routines.sql), admin only and only without history
-- Checks it uses: fn_check_person (04c_1_helpers.sql).
-- Read only, to try in pgAdmin:   SELECT * FROM lms.fn_list_students(NULL, NULL, 10, 0);
-- How it runs: reset.ps1 loads every database/0*.sql in file-name order (this one after 04b_auth.sql, before 04d_security.sql).
-- In pgAdmin, connected to the built database, the whole file can be run again: it only uses CREATE OR REPLACE.
-- Path of every call: page (button) -> PHP file -> one prepared statement inside tx() (src/auth.php, db_tx() in src/db.php sets
-- app.actor_type and app.actor_id) -> the routine below -> the table and a row in audit_logs. Line numbers are from this build.

SET search_path = lms, public;
SET client_min_messages = warning;

-- Manage Users, Add user: a new student with a temporary password they must change at the first sign-in.
CREATE OR REPLACE FUNCTION fn_create_student(p_first_name text, p_middle_name text, p_last_name text, p_course text,
                                             p_year_level int, p_contact_number text, p_email text, p_password_hash text,
                                             p_staff_id int)
RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE v_email text := lower(btrim(coalesce(p_email, ''))); v_id int;
BEGIN
  PERFORM fn_check_staff(p_staff_id);
  PERFORM fn_check_person(p_first_name, p_middle_name, p_last_name, v_email, p_contact_number);
  IF coalesce(btrim(p_course), '') = '' THEN PERFORM fn_rule('Pick a course from the list or type a new one.'); END IF;
  IF char_length(btrim(p_course)) > 80 THEN PERFORM fn_rule('The course can be at most 80 characters.'); END IF;
  IF p_year_level IS NULL OR p_year_level NOT BETWEEN 1 AND 6 THEN PERFORM fn_rule('Choose a year level from 1 to 6.'); END IF;
  PERFORM fn_auth_check_hash(p_password_hash);
  IF EXISTS (SELECT 1 FROM student s WHERE s.email = v_email) THEN
    PERFORM fn_rule('Another student already uses this email.');
  END IF;
  INSERT INTO student (first_name, middle_name, last_name, course, year_level, contact_number, email, password_hash, must_change_password)
  VALUES (btrim(p_first_name), nullif(btrim(coalesce(p_middle_name, '')), ''), btrim(p_last_name), btrim(p_course), p_year_level,
          nullif(btrim(coalesce(p_contact_number, '')), ''), v_email, p_password_hash, true)
  RETURNING student_id INTO v_id;
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION fn_update_student(p_student_id int, p_first_name text, p_middle_name text, p_last_name text,
                                             p_course text, p_year_level int, p_contact_number text, p_email text, p_staff_id int)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE v_email text := lower(btrim(coalesce(p_email, '')));
BEGIN
  PERFORM fn_check_staff(p_staff_id);
  PERFORM 1 FROM student s WHERE s.student_id = p_student_id FOR UPDATE;
  IF NOT FOUND THEN PERFORM fn_rule('That account no longer exists. Reload the page.', 'LM002'); END IF;
  PERFORM fn_check_person(p_first_name, p_middle_name, p_last_name, v_email, p_contact_number);
  IF coalesce(btrim(p_course), '') = '' THEN PERFORM fn_rule('Pick a course from the list or type a new one.'); END IF;
  IF char_length(btrim(p_course)) > 80 THEN PERFORM fn_rule('The course can be at most 80 characters.'); END IF;
  IF p_year_level IS NULL OR p_year_level NOT BETWEEN 1 AND 6 THEN PERFORM fn_rule('Choose a year level from 1 to 6.'); END IF;
  IF EXISTS (SELECT 1 FROM student s WHERE s.email = v_email AND s.student_id <> p_student_id) THEN
    PERFORM fn_rule('Another student already uses this email.');
  END IF;
  UPDATE student s
     SET first_name = btrim(p_first_name), middle_name = nullif(btrim(coalesce(p_middle_name, '')), ''), last_name = btrim(p_last_name),
         course = btrim(p_course), year_level = p_year_level, contact_number = nullif(btrim(coalesce(p_contact_number, '')), ''),
         email = v_email
   WHERE s.student_id = p_student_id;
END $$;

-- Manage Users, Students: the same columns as v_user_directory, plus total_count. p_active NULL means everyone.
CREATE OR REPLACE FUNCTION fn_list_students(p_search text DEFAULT NULL, p_active boolean DEFAULT NULL,
                                            p_limit int DEFAULT 25, p_offset int DEFAULT 0)
RETURNS TABLE (user_type text, user_id int, full_name text, email text, contact_number text, detail text, is_active boolean,
               joined_on date, first_name text, middle_name text, last_name text, course text, year_level smallint,
               department text, "position" text, must_change_password boolean, has_history boolean, is_signed_in boolean, last_seen timestamptz, total_count bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT u.user_type, u.user_id, u.full_name::text, u.email::text, u.contact_number::text, u.detail::text, u.is_active,
         u.joined_on, u.first_name::text, u.middle_name::text, u.last_name::text, u.course::text, u.year_level,
         u.department::text, u.position::text, u.must_change_password, u.has_history, u.is_signed_in, u.last_seen, count(*) OVER ()
    FROM v_user_directory u
   WHERE u.user_type = 'student'
     AND (p_active IS NULL OR u.is_active = p_active)
     AND (coalesce(btrim(p_search), '') = '' OR u.full_name ILIKE fn_like(btrim(p_search)) OR u.email ILIKE fn_like(btrim(p_search))
          OR concat_ws(' ', u.first_name, u.middle_name, u.last_name) ILIKE fn_like(btrim(p_search)))
   ORDER BY u.is_active DESC, u.last_name, u.first_name, u.user_id
   LIMIT fn_page_limit(p_limit) OFFSET fn_page_offset(p_offset)
$$;

CREATE OR REPLACE FUNCTION fn_get_student(p_student_id int)
RETURNS TABLE (student_id int, first_name text, middle_name text, last_name text, course text, year_level smallint,
               contact_number text, email text, is_active boolean, must_change_password boolean, date_registered date)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT s.student_id, s.first_name::text, s.middle_name::text, s.last_name::text, s.course::text, s.year_level,
         s.contact_number::text, s.email::text, s.is_active, s.must_change_password, s.date_registered
    FROM student s WHERE s.student_id = p_student_id
$$;

CREATE OR REPLACE FUNCTION fn_list_courses()
RETURNS TABLE (course text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT DISTINCT s.course::text FROM student s ORDER BY 1
$$;

-- Teachers: the same trio.
CREATE OR REPLACE FUNCTION fn_create_teacher(p_first_name text, p_middle_name text, p_last_name text, p_department text,
                                             p_contact_number text, p_email text, p_password_hash text, p_staff_id int)
RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE v_email text := lower(btrim(coalesce(p_email, ''))); v_id int;
BEGIN
  PERFORM fn_check_staff(p_staff_id);
  PERFORM fn_check_person(p_first_name, p_middle_name, p_last_name, v_email, p_contact_number);
  IF coalesce(btrim(p_department), '') = '' THEN PERFORM fn_rule('Pick a department from the list or type a new one.'); END IF;
  IF char_length(btrim(p_department)) > 80 THEN PERFORM fn_rule('The department can be at most 80 characters.'); END IF;
  PERFORM fn_auth_check_hash(p_password_hash);
  IF EXISTS (SELECT 1 FROM teacher t WHERE t.email = v_email) THEN
    PERFORM fn_rule('Another teacher already uses this email.');
  END IF;
  INSERT INTO teacher (first_name, middle_name, last_name, department, contact_number, email, password_hash, must_change_password)
  VALUES (btrim(p_first_name), nullif(btrim(coalesce(p_middle_name, '')), ''), btrim(p_last_name), btrim(p_department),
          nullif(btrim(coalesce(p_contact_number, '')), ''), v_email, p_password_hash, true)
  RETURNING teacher_id INTO v_id;
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION fn_update_teacher(p_teacher_id int, p_first_name text, p_middle_name text, p_last_name text,
                                             p_department text, p_contact_number text, p_email text, p_staff_id int)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE v_email text := lower(btrim(coalesce(p_email, '')));
BEGIN
  PERFORM fn_check_staff(p_staff_id);
  PERFORM 1 FROM teacher t WHERE t.teacher_id = p_teacher_id FOR UPDATE;
  IF NOT FOUND THEN PERFORM fn_rule('That account no longer exists. Reload the page.', 'LM002'); END IF;
  PERFORM fn_check_person(p_first_name, p_middle_name, p_last_name, v_email, p_contact_number);
  IF coalesce(btrim(p_department), '') = '' THEN PERFORM fn_rule('Pick a department from the list or type a new one.'); END IF;
  IF char_length(btrim(p_department)) > 80 THEN PERFORM fn_rule('The department can be at most 80 characters.'); END IF;
  IF EXISTS (SELECT 1 FROM teacher t WHERE t.email = v_email AND t.teacher_id <> p_teacher_id) THEN
    PERFORM fn_rule('Another teacher already uses this email.');
  END IF;
  UPDATE teacher t
     SET first_name = btrim(p_first_name), middle_name = nullif(btrim(coalesce(p_middle_name, '')), ''), last_name = btrim(p_last_name),
         department = btrim(p_department), contact_number = nullif(btrim(coalesce(p_contact_number, '')), ''), email = v_email
   WHERE t.teacher_id = p_teacher_id;
END $$;

CREATE OR REPLACE FUNCTION fn_list_teachers(p_search text DEFAULT NULL, p_active boolean DEFAULT NULL,
                                            p_limit int DEFAULT 25, p_offset int DEFAULT 0)
RETURNS TABLE (user_type text, user_id int, full_name text, email text, contact_number text, detail text, is_active boolean,
               joined_on date, first_name text, middle_name text, last_name text, course text, year_level smallint,
               department text, "position" text, must_change_password boolean, has_history boolean, is_signed_in boolean, last_seen timestamptz, total_count bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT u.user_type, u.user_id, u.full_name::text, u.email::text, u.contact_number::text, u.detail::text, u.is_active,
         u.joined_on, u.first_name::text, u.middle_name::text, u.last_name::text, u.course::text, u.year_level,
         u.department::text, u.position::text, u.must_change_password, u.has_history, u.is_signed_in, u.last_seen, count(*) OVER ()
    FROM v_user_directory u
   WHERE u.user_type = 'teacher'
     AND (p_active IS NULL OR u.is_active = p_active)
     AND (coalesce(btrim(p_search), '') = '' OR u.full_name ILIKE fn_like(btrim(p_search)) OR u.email ILIKE fn_like(btrim(p_search))
          OR concat_ws(' ', u.first_name, u.middle_name, u.last_name) ILIKE fn_like(btrim(p_search)))
   ORDER BY u.is_active DESC, u.last_name, u.first_name, u.user_id
   LIMIT fn_page_limit(p_limit) OFFSET fn_page_offset(p_offset)
$$;

CREATE OR REPLACE FUNCTION fn_get_teacher(p_teacher_id int)
RETURNS TABLE (teacher_id int, first_name text, middle_name text, last_name text, department text, contact_number text,
               email text, is_active boolean, must_change_password boolean, date_registered date)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT t.teacher_id, t.first_name::text, t.middle_name::text, t.last_name::text, t.department::text,
         t.contact_number::text, t.email::text, t.is_active, t.must_change_password, t.date_registered
    FROM teacher t WHERE t.teacher_id = p_teacher_id
$$;

CREATE OR REPLACE FUNCTION fn_list_departments()
RETURNS TABLE (department text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT DISTINCT t.department::text FROM teacher t ORDER BY 1
$$;
