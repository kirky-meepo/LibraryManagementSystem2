-- 04e_class_names.sql: the names the class document (Doc 2, Database Security) uses for the security routines:
-- register_user, authenticate_user, generate_otp, verify_otp and the view audit_logs. Each is a thin entry point over the
-- routine that already does the work (fn_register_user, ... in 04d_security.sql), so a rule lives in exactly one place.
-- The routines of Doc 1 (Transaction) and Doc 3 (delete a book, delete a fine) are in the member files: borrow_book, return_book,
-- mark_overdue_transactions and delete_wrong_transaction in 04c_5_transaction_pugnaria.sql, fn_delete_book in
-- 04c_2_book_surban.sql, fn_delete_fine in 04c_6_fine_jaramel.sql, view_transactions in 04c_5.
-- Every routine is SECURITY DEFINER, owned by lms_owner (05_roles.sql), with a fixed search_path.

SET search_path = lms, public;
SET client_min_messages = warning;

-- ---------------------------------------------------------------------------
-- Doc 2: the names the document uses for the security routines (04d_security.sql has the work and the comments).
-- They return exactly what the fn_ routine returns, and like it they never raise an error.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION register_user(p_user_type text, p_first_name text, p_middle_name text, p_last_name text, p_email text,
  p_password text, p_course text, p_year_level int, p_department text, p_contact_number text, p_ip inet)
RETURNS TABLE (status text, user_id int, message text, error_code text)
LANGUAGE sql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT * FROM fn_register_user(p_user_type, p_first_name, p_middle_name, p_last_name, p_email, p_password, p_course,
                                 p_year_level, p_department, p_contact_number, p_ip)
$$;

CREATE OR REPLACE FUNCTION authenticate_user(p_email text, p_ip inet, p_kind text, p_password text)
RETURNS TABLE (status text, tries_left int, lock_minutes int, user_type text, user_id int, role text,
               display_name text, must_change_password boolean, error_code text)
LANGUAGE sql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT * FROM fn_authenticate_user(p_email, p_ip, p_kind, p_password)
$$;

CREATE OR REPLACE FUNCTION generate_otp(p_user_type text, p_user_id int, p_ip inet)
RETURNS TABLE (status text, code text, to_email text, to_name text, valid_until timestamptz, error_code text)
LANGUAGE sql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT * FROM fn_generate_otp(p_user_type, p_user_id, p_ip)
$$;

CREATE OR REPLACE FUNCTION verify_otp(p_user_type text, p_user_id int, p_code text, p_ip inet)
RETURNS TABLE (status text, tries_left int, error_code text)
LANGUAGE sql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT * FROM fn_verify_otp(p_user_type, p_user_id, p_code, p_ip)
$$;

-- audit_logs: the document's name for the audit trail. A view over audit_log, so there is still one trail and one trigger
-- (fn_audit, which reads who is acting from app.actor_type and app.actor_id) and nothing is written twice.
CREATE OR REPLACE VIEW audit_logs AS SELECT * FROM audit_log;
