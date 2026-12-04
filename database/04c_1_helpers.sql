-- 04c_1_helpers.sql: the small routines every member file below uses (not owned by one member).
--   fn_like, fn_page_limit, fn_page_offset   search pattern and paging for every fn_list_* routine
--   fn_check_person                           names, email and contact number checked with the forms' sentences
--   fn_acting_staff                           the staff member who does something: the one named, else the one signed in
-- The member files are 04c_2 (Book), 04c_3 (Student and Teacher), 04c_4 (Staff), 04c_5 (Transaction), 04c_6 (Fine).
-- All routines are SECURITY DEFINER with search_path = lms, pg_temp, and PUBLIC cannot run them (04c_7 takes it away, except for fn_acting_staff: only 05_roles.sql does that one).
-- They return plain tables and never password_hash. Every list takes optional filters plus p_limit and p_offset
-- (default 25 and 0) and returns total_count (count(*) OVER ()) on every row, so the pagers keep working.
-- Errors use the existing codes: LM001 a rule, LM002 not found, LM004 not allowed.

SET search_path = lms, public;
SET client_min_messages = warning;

-- "contains" pattern for ILIKE, with %, _ and \ taken literally (the same as like_contains() in PHP).
CREATE OR REPLACE FUNCTION fn_like(p_text text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = lms, pg_temp AS $$
  SELECT '%' || replace(replace(replace(coalesce(p_text, ''), '\', '\\'), '%', '\%'), '_', '\_') || '%'
$$;

CREATE OR REPLACE FUNCTION fn_page_limit(p_limit int) RETURNS int
LANGUAGE sql IMMUTABLE AS $$ SELECT least(greatest(coalesce(p_limit, 25), 1), 500) $$;

CREATE OR REPLACE FUNCTION fn_page_offset(p_offset int) RETURNS int
LANGUAGE sql IMMUTABLE AS $$ SELECT greatest(coalesce(p_offset, 0), 0) $$;

-- Names, email and contact number, with the same sentences the forms use.
CREATE OR REPLACE FUNCTION fn_check_person(p_first text, p_middle text, p_last text, p_email text, p_contact text)
RETURNS void LANGUAGE plpgsql IMMUTABLE SET search_path = lms, pg_temp AS $$
BEGIN
  IF coalesce(btrim(p_first), '') = '' THEN PERFORM fn_rule('Type the first name.'); END IF;
  IF coalesce(btrim(p_last), '') = '' THEN PERFORM fn_rule('Type the last name.'); END IF;
  IF char_length(btrim(p_first)) > 60 OR char_length(btrim(p_last)) > 60 OR char_length(btrim(coalesce(p_middle, ''))) > 60 THEN
    PERFORM fn_rule('Names can be at most 60 characters.');
  END IF;
  IF p_email IS NOT NULL AND (char_length(btrim(p_email)) > 254 OR btrim(p_email) !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$') THEN
    PERFORM fn_rule('Type a full email address, for example juan.cruz@school.edu.');
  END IF;
  IF nullif(btrim(coalesce(p_contact, '')), '') IS NOT NULL AND btrim(p_contact) !~ '^[0-9+()\-\s]{7,20}$' THEN
    PERFORM fn_rule('Use digits, spaces, + ( ) or -, up to 20 characters, for example 0917 555 0142.');
  END IF;
END $$;

-- The staff member who does something: the one named, else the one signed in (app.actor_id, set by the site).
CREATE OR REPLACE FUNCTION fn_acting_staff(p_staff_id int) RETURNS int
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
BEGIN
  IF p_staff_id IS NOT NULL THEN
    RETURN p_staff_id;
  END IF;
  IF fn_actor_type() = 'staff' AND fn_actor_id() IS NOT NULL THEN
    RETURN fn_actor_id();
  END IF;
  PERFORM fn_rule('Say which staff member does this (p_staff_id), or sign in as staff first.', 'LM004');
  RETURN NULL;
END $$;
