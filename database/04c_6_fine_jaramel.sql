-- 04c_6_fine_jaramel.sql: FINE, owned by Danriel Jaramel (PC318 Group 7). Table: fine.
--   Create  fn_create_fine     Fines, Add fine (staff)    public/librarian/fines.php:29   (overdue and lost fines still come from fn_return_book)
--   Read    fn_list_fines      Fines                      public/librarian/fines.php:81
--                              My Borrowed Books          public/member/borrowed.php:15
--           fn_get_fine        one fine                   public/librarian/fines.php:16
--   Update  fn_pay_fine, fn_waive_fine (02_routines.sql)
--   Delete  fn_delete_fine     database only (admin); a paid or waived fine is money history and stays.
--                              The site's role lms_app cannot run it (05_roles.sql); a superuser or lms_owner can, for example in pgAdmin.
-- Read only, to try in pgAdmin:   SELECT * FROM lms.fn_list_fines(NULL, NULL, NULL, NULL, 10, 0);
-- With row level security on and nobody acting, the read routines (fn_list_fines, fn_get_fine) show nothing: they take no
-- staff id, so set app.actor_type and app.actor_id first (in the same transaction or statement; pgAdmin autocommits).
-- How it runs: reset.ps1 loads every database/0*.sql in file-name order (this one after 04b_auth.sql, before 04d_security.sql).
-- In pgAdmin, connected to the built database, the whole file can be run again: it only uses CREATE OR REPLACE.
-- Path of every call: page (button) -> PHP file -> one prepared statement inside tx() (src/auth.php, db_tx() in src/db.php sets
-- app.actor_type and app.actor_id) -> the routine below -> the table and a row in audit_log. Line numbers are from this build.

SET search_path = lms, public;
SET client_min_messages = warning;

-- Fines, Add fine: a fine the desk adds by hand (for example damage found later). A damaged fine can be added any time.
-- An overdue or lost fine only once the loan is back, because fn_return_book makes it then; at most one of each per loan.
CREATE OR REPLACE FUNCTION fn_create_fine(p_transaction_id int, p_fine_type text, p_amount numeric, p_staff_id int)
RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  v_title text; v_status text; v_id int;
  v_type  text := coalesce(current_setting('app.actor_type', true), '');
  v_aid   text := coalesce(current_setting('app.actor_id', true), '');
BEGIN
  PERFORM fn_check_staff(p_staff_id);
  -- Nobody signed in (pgAdmin): act as this staff member for the call, before the first read, or row level security
  -- hides the loan ("does not exist"). The settings are put back at the end.
  IF v_type = '' THEN
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', p_staff_id::text, true);
  END IF;
  PERFORM fn_check_shift(p_staff_id);
  SELECT b.title, x.status INTO v_title, v_status FROM transaction x JOIN book b ON b.book_id = x.book_id
   WHERE x.transaction_id = p_transaction_id FOR UPDATE OF x;
  IF v_title IS NULL THEN PERFORM fn_rule('That loan does not exist. Choose a loan from the list.', 'LM002'); END IF;
  IF p_fine_type IS NULL OR p_fine_type NOT IN ('overdue', 'lost', 'damaged') THEN
    PERFORM fn_rule('Choose the kind of fine: overdue, lost or damaged.');
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 OR p_amount > 99999999.99 THEN
    PERFORM fn_rule('The amount must be more than ₱0.00, for example 300 or 300.50.');
  END IF;
  IF p_fine_type IN ('overdue', 'lost') AND v_status IN ('borrowed', 'overdue') THEN
    PERFORM fn_rule('This loan is still out. Its overdue or lost fine is made when it is returned. Mark it returned first, or add a damaged fine.');
  END IF;
  IF p_fine_type = 'overdue' AND EXISTS (SELECT 1 FROM fine f WHERE f.transaction_id = p_transaction_id AND f.fine_type = 'overdue') THEN
    PERFORM fn_rule(format('The loan of “%s” already has an overdue fine. A loan gets at most one.', v_title));
  END IF;
  IF p_fine_type = 'lost' AND EXISTS (SELECT 1 FROM fine f WHERE f.transaction_id = p_transaction_id AND f.fine_type = 'lost') THEN
    PERFORM fn_rule(format('The loan of “%s” already has a lost fine. A loan gets at most one.', v_title));
  END IF;
  INSERT INTO fine (transaction_id, fine_type, amount) VALUES (p_transaction_id, p_fine_type, round(p_amount, 2))
  RETURNING fine_id INTO v_id;
  PERFORM set_config('app.actor_type', v_type, true), set_config('app.actor_id', v_aid, true);
  RETURN v_id;
END $$;

-- Fines and the member fines section. p_status: unpaid, paid, waived, or NULL / all.
-- A member's own list shows unpaid fines first.
CREATE OR REPLACE FUNCTION fn_list_fines(p_status text DEFAULT NULL, p_search text DEFAULT NULL,
                                         p_student_id int DEFAULT NULL, p_teacher_id int DEFAULT NULL,
                                         p_limit int DEFAULT 25, p_offset int DEFAULT 0)
RETURNS TABLE (fine_id int, transaction_id int, fine_type text, amount numeric, date_issued date, date_paid date, status text,
               waived_reason text, book_id int, date_borrowed date, due_date date, date_returned date, loan_status text,
               student_id int, teacher_id int, borrower_type text, borrower_id int, borrower_name text, borrower_email text,
               book_title text, total_count bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT v.fine_id, v.transaction_id, v.fine_type::text, v.amount::numeric, v.date_issued, v.date_paid, v.status::text,
         v.waived_reason, v.book_id, v.date_borrowed, v.due_date, v.date_returned, v.loan_status::text,
         v.student_id, v.teacher_id, v.borrower_type, v.borrower_id, v.borrower_name::text, v.borrower_email::text,
         v.book_title::text, count(*) OVER ()
    FROM v_fine_detail v
   WHERE (p_status IS NULL OR p_status = 'all' OR v.status = p_status)
     AND (p_student_id IS NULL OR v.student_id = p_student_id)
     AND (p_teacher_id IS NULL OR v.teacher_id = p_teacher_id)
     AND (coalesce(btrim(p_search), '') = '' OR v.borrower_name ILIKE fn_like(btrim(p_search))
          OR v.borrower_email ILIKE fn_like(btrim(p_search)) OR v.book_title ILIKE fn_like(btrim(p_search)))
   ORDER BY CASE WHEN p_student_id IS NOT NULL OR p_teacher_id IS NOT NULL THEN v.status <> 'unpaid' END,
            v.date_issued DESC, v.fine_id DESC
   LIMIT fn_page_limit(p_limit) OFFSET fn_page_offset(p_offset)
$$;

CREATE OR REPLACE FUNCTION fn_get_fine(p_fine_id int)
RETURNS TABLE (fine_id int, transaction_id int, fine_type text, amount numeric, date_issued date, date_paid date, status text,
               waived_reason text, book_id int, date_borrowed date, due_date date, date_returned date, loan_status text,
               student_id int, teacher_id int, borrower_type text, borrower_id int, borrower_name text, borrower_email text,
               book_title text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT v.fine_id, v.transaction_id, v.fine_type::text, v.amount::numeric, v.date_issued, v.date_paid, v.status::text,
         v.waived_reason, v.book_id, v.date_borrowed, v.due_date, v.date_returned, v.loan_status::text,
         v.student_id, v.teacher_id, v.borrower_type, v.borrower_id, v.borrower_name::text, v.borrower_email::text,
         v.book_title::text
    FROM v_fine_detail v WHERE v.fine_id = p_fine_id
$$;

-- ---------------------------------------------------------------------------
-- Delete (admin only, only an unpaid fine)
-- ---------------------------------------------------------------------------

-- fn_delete_fine: a fine that was added by mistake and is still unpaid. A paid or waived fine is money history and stays.
CREATE OR REPLACE FUNCTION fn_delete_fine(p_fine_id int, p_staff_id int DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  v_staff  int := fn_acting_staff(p_staff_id);
  v_status text;
  v_type   text := coalesce(current_setting('app.actor_type', true), '');
  v_id     text := coalesce(current_setting('app.actor_id', true), '');
BEGIN
  -- Nobody signed in (pgAdmin): act as this staff member from the start, before the first read, or row level security
  -- hides the fine from this routine ("does not exist"). The settings are put back at the end.
  IF v_type = '' THEN
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_staff::text, true);
  END IF;
  PERFORM fn_check_staff(v_staff, true);
  SELECT f.status INTO v_status FROM fine f WHERE f.fine_id = p_fine_id FOR UPDATE;
  IF v_status IS NULL THEN
    PERFORM fn_rule('That fine does not exist.', 'LM002');
  END IF;
  IF v_status <> 'unpaid' THEN
    PERFORM fn_rule(format('This fine is already %s, so it is money history and stays. Only an unpaid fine can be deleted.', v_status));
  END IF;
  PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_staff::text, true);
  DELETE FROM fine WHERE fine_id = p_fine_id;
  PERFORM set_config('app.actor_type', v_type, true), set_config('app.actor_id', v_id, true);
END $$;
