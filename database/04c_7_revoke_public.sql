-- 04c_7_revoke_public.sql: takes PUBLIC away from the routines named in the list below (the helpers and the Create, Read and
-- Update routines that used to be in 04c_crud.sql). 05_roles.sql also revokes everything in the schema from PUBLIC, including
-- the procedures and the Doc 1 / Doc 3 routines, so this is a second lock kept next to the routines it was written for.

SET search_path = lms, public;
SET client_min_messages = warning;

-- PUBLIC runs none of these (05_roles.sql also revokes everything in the schema from PUBLIC).
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT p.oid::regprocedure AS sig
      FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'lms'
       AND p.proname IN ('fn_like', 'fn_page_limit', 'fn_page_offset', 'fn_check_person', 'fn_isbn_normalize', 'fn_tidy_category',
                         'fn_check_book', 'fn_create_book', 'fn_update_book_details', 'fn_list_books', 'fn_get_book',
                         'fn_list_categories', 'fn_create_student', 'fn_update_student', 'fn_list_students', 'fn_get_student',
                         'fn_list_courses', 'fn_create_teacher', 'fn_update_teacher', 'fn_list_teachers', 'fn_get_teacher',
                         'fn_list_departments', 'fn_create_staff', 'fn_update_staff', 'fn_update_my_profile', 'fn_list_staff',
                         'fn_get_staff', 'fn_list_transactions', 'fn_get_transaction', 'fn_create_fine', 'fn_list_fines', 'fn_get_fine')
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', r.sig);
  END LOOP;
END $$;
