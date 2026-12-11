-- 04c_5_transaction_pugnaria.sql: TRANSACTION (a loan), owned by Kirk Pugnaria (PC318 Group 7). Table: transaction.
--   Create  borrow_book                    Issue Book, Walk-in tab   public/librarian/issue.php:34   (checks and inserts the loan itself)
--   Read    view_transactions              Issued Books              public/librarian/issued.php:40
--                                          My Borrowed Books         public/member/borrowed.php:13
--                                          Add fine loan list        public/librarian/fines.php:85
--                                          Catalog, "You have this book"   public/member/catalog.php:52
--           fn_get_transaction             one loan                  public/librarian/issued.php:27
--   Update  return_book                    Issued Books, Mark returned   public/api/loan_return.php:36   (works out the fines itself)
--           mark_overdue_transactions      dashboard, Issued Books, member pages   public/librarian/dashboard.php:12, issued.php:10, src/member.php:64
--   Delete  delete_wrong_transaction       database only (admin); a returned or lost loan, or one with a fine, is history and stays.
--                                          The site's role lms_app cannot run it (05_roles.sql); a superuser or lms_owner can, for example in pgAdmin.
-- The loan statuses are stored in lower case (borrowed, returned, overdue, lost); view_transactions accepts them in any case.
-- Needs fn_acting_staff (04c_1_helpers.sql) and, at run time, fn_check_staff (02_routines.sql) and fn_check_shift (04d_security.sql).
-- Read only, to try in pgAdmin:   SELECT * FROM lms.view_transactions('all', NULL, NULL, NULL, NULL, NULL, 10, 0);
-- With row level security on and nobody acting, the read routines (view_transactions, fn_get_transaction) show nothing: they
-- take no staff id, so set app.actor_type and app.actor_id first (in the same transaction or statement; pgAdmin autocommits).
-- How it runs: reset.ps1 loads every database/0*.sql in file-name order (this one after 04b_auth.sql, before 04d_security.sql).
-- In pgAdmin, connected to the built database, the whole file can be run again: it only uses CREATE OR REPLACE.
-- Path of every call: page (button) -> PHP file -> one prepared statement inside tx() (src/auth.php, db_tx() in src/db.php sets
-- app.actor_type and app.actor_id) -> the routine below -> the table and a row in audit_logs. Line numbers are from this build.

SET search_path = lms, public;
SET client_min_messages = warning;

-- ---------------------------------------------------------------------------
-- Create
-- ---------------------------------------------------------------------------
-- This one is in book_surban
-- borrow_book: lend one copy, a walk-in loan with no request. Inserts the loan as 'borrowed' and takes one copy off the
-- shelf (copies_available - 1). Same checks as fn_create_request, plus the desk hours and a due date that is not in the past
-- or more than 180 days away. p_due_date is optional (the loan period from Settings when empty). INOUT p_transaction_id
-- hands back the new loan's id. A teacher borrows with p_student_id NULL and p_teacher_id set.
CREATE OR REPLACE PROCEDURE borrow_book(p_student_id int, p_book_id int, p_staff_id int, p_due_date date DEFAULT NULL,
                                        INOUT p_transaction_id int DEFAULT NULL, p_teacher_id int DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  v_name text; v_title text; v_available int; v_archived boolean; v_days int; v_id int;
  v_type text := coalesce(current_setting('app.actor_type', true), '');
  v_aid  text := coalesce(current_setting('app.actor_id', true), '');
BEGIN
  PERFORM fn_check_staff(p_staff_id);
  -- Nobody signed in (pgAdmin): act as this staff member for the call, before the borrower's loans and fines are read
  -- (row level security hides them otherwise), so the audit row names the staff member. Whoever was acting is put back
  -- at the end.
  IF v_type = '' THEN
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', p_staff_id::text, true);
  END IF;
  PERFORM fn_check_shift(p_staff_id);
  v_name := fn_check_borrower(p_student_id, p_teacher_id);
  IF p_due_date IS NOT NULL AND p_due_date < current_date THEN
    PERFORM fn_rule('The due date cannot be in the past.');
  END IF;
  IF p_due_date IS NOT NULL AND p_due_date > current_date + 180 THEN
    PERFORM fn_rule('The due date is too far away: the longest loan is 180 days.');
  END IF;

  SELECT b.title, b.copies_available, b.is_archived INTO v_title, v_available, v_archived
    FROM book b WHERE b.book_id = p_book_id FOR UPDATE;
  IF v_title IS NULL THEN PERFORM fn_rule('That book does not exist.', 'LM002'); END IF;
  IF v_archived THEN PERFORM fn_rule(format('“%s” is archived and cannot be lent.', v_title)); END IF;

  IF EXISTS (SELECT 1 FROM book_request r
              WHERE r.book_id = p_book_id AND r.status IN ('pending', 'approved')
                AND (r.student_id = p_student_id OR r.teacher_id = p_teacher_id)) THEN
    PERFORM fn_rule(format('%s already has an open request for “%s”. Issue it from Requests instead.', v_name, v_title));
  END IF;
  IF v_available < 1 THEN
    PERFORM fn_rule(format('No copy of “%s” is on the shelf right now.', v_title), 'LM003');
  END IF;

  UPDATE book SET copies_available = copies_available - 1 WHERE book_id = p_book_id;

  v_days := CASE WHEN p_student_id IS NOT NULL THEN fn_setting_int('loan_days_student', 14)
                 ELSE fn_setting_int('loan_days_teacher', 14) END;

  INSERT INTO transaction (student_id, teacher_id, book_id, staff_id, request_id, date_borrowed, due_date, status)
  VALUES (p_student_id, p_teacher_id, p_book_id, p_staff_id, NULL, current_date, coalesce(p_due_date, current_date + v_days), 'borrowed')
  RETURNING transaction_id INTO v_id;
  PERFORM set_config('app.actor_type', v_type, true), set_config('app.actor_id', v_aid, true);
  p_transaction_id := v_id;
END $$;

-- ---------------------------------------------------------------------------
-- Read
-- ---------------------------------------------------------------------------

-- Issued Books and My Borrowed Books. p_status: borrowed, overdue, returned, lost (as shown, so a borrowed loan past
-- its due date counts as overdue), active (borrowed or overdue), past (returned or lost), or NULL / all.
-- Members always pass their own id from the session.
-- view_transactions (Doc 1): the Read function for loans. It reads v_loan_detail, which inner-joins book and staff and
-- left-joins student and teacher (a loan has exactly one of the two borrowers). p_status is case-insensitive and also
-- takes active (borrowed + overdue) and past (returned + lost); p_search looks in the borrower's name and email and
-- the title. The first two arguments are the ones the document names; the rest filter and page.
CREATE OR REPLACE FUNCTION view_transactions(p_status text DEFAULT NULL, p_search text DEFAULT NULL,
                                                p_date_from date DEFAULT NULL, p_date_to date DEFAULT NULL,
                                                p_student_id int DEFAULT NULL, p_teacher_id int DEFAULT NULL,
                                                p_limit int DEFAULT 25, p_offset int DEFAULT 0)
RETURNS TABLE (transaction_id int, student_id int, teacher_id int, book_id int, staff_id int, request_id int,
               date_borrowed date, due_date date, date_returned date, status text, display_status text,
               borrower_type text, borrower_id int, borrower_first_name text, borrower_name text, borrower_email text,
               book_title text, book_author text, isbn text, replacement_cost numeric, issued_by_name text,
               days_late int, days_left int, fine_so_far numeric, fines_total numeric, fines_unpaid numeric, total_count bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT v.transaction_id, v.student_id, v.teacher_id, v.book_id, v.staff_id, v.request_id,
         v.date_borrowed, v.due_date, v.date_returned, v.status::text, v.display_status::text,
         v.borrower_type, v.borrower_id, v.borrower_first_name::text, v.borrower_name::text, v.borrower_email::text,
         v.book_title::text, v.book_author::text, v.isbn::text, v.replacement_cost::numeric, v.issued_by_name::text,
         v.days_late, v.days_left, v.fine_so_far::numeric, v.fines_total::numeric, v.fines_unpaid::numeric,
         count(*) OVER ()
    FROM v_loan_detail v
   WHERE (p_status IS NULL OR lower(p_status) = 'all' OR v.display_status = lower(p_status)
          OR (lower(p_status) = 'active' AND v.status IN ('borrowed', 'overdue'))
          OR (lower(p_status) = 'past' AND v.status IN ('returned', 'lost')))
     AND (p_date_from IS NULL OR v.date_borrowed >= p_date_from)
     AND (p_date_to IS NULL OR v.date_borrowed <= p_date_to)
     AND (p_student_id IS NULL OR v.student_id = p_student_id)
     AND (p_teacher_id IS NULL OR v.teacher_id = p_teacher_id)
     AND (coalesce(btrim(p_search), '') = '' OR v.borrower_name ILIKE fn_like(btrim(p_search))
          OR v.borrower_email ILIKE fn_like(btrim(p_search)) OR v.book_title ILIKE fn_like(btrim(p_search)))
   ORDER BY CASE WHEN lower(p_status) IN ('borrowed', 'active') THEN v.due_date END,
            CASE WHEN lower(p_status) = 'overdue' THEN v.days_late END DESC,
            CASE WHEN lower(p_status) IN ('borrowed', 'active', 'overdue') THEN v.transaction_id END,
            coalesce(v.date_returned, v.due_date) DESC, v.transaction_id DESC
   LIMIT fn_page_limit(p_limit) OFFSET fn_page_offset(p_offset)
$$;

CREATE OR REPLACE FUNCTION fn_get_transaction(p_transaction_id int)
RETURNS TABLE (transaction_id int, student_id int, teacher_id int, book_id int, staff_id int, request_id int,
               date_borrowed date, due_date date, date_returned date, status text, display_status text,
               borrower_type text, borrower_id int, borrower_first_name text, borrower_name text, borrower_email text,
               book_title text, book_author text, isbn text, replacement_cost numeric, issued_by_name text,
               days_late int, days_left int, fine_so_far numeric, fines_total numeric, fines_unpaid numeric)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT v.transaction_id, v.student_id, v.teacher_id, v.book_id, v.staff_id, v.request_id,
         v.date_borrowed, v.due_date, v.date_returned, v.status::text, v.display_status::text,
         v.borrower_type, v.borrower_id, v.borrower_first_name::text, v.borrower_name::text, v.borrower_email::text,
         v.book_title::text, v.book_author::text, v.isbn::text, v.replacement_cost::numeric, v.issued_by_name::text,
         v.days_late, v.days_left, v.fine_so_far::numeric, v.fines_total::numeric, v.fines_unpaid::numeric
    FROM v_loan_detail v WHERE v.transaction_id = p_transaction_id
$$;

-- ---------------------------------------------------------------------------
-- Update: return, mark overdue
-- ---------------------------------------------------------------------------

-- return_book: bring a loan back. Sets 'returned' and puts the copy back (copies_available + 1). condition: good, damaged
-- or lost (a lost copy leaves copies_total). Late days, damage and loss make the fines. p_staff_id defaults to the
-- signed-in staff member. INOUT p_fine_id hands back the id of the first fine made, or NULL when there is none.
CREATE OR REPLACE PROCEDURE return_book(p_transaction_id int, p_staff_id int DEFAULT NULL, p_condition text DEFAULT 'good',
                                        p_damage_amount numeric DEFAULT NULL, INOUT p_fine_id int DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  v_staff int := fn_acting_staff(p_staff_id);
  t transaction%ROWTYPE; v_cost numeric; v_days int; v_fine int; v_extra int;
  v_type text := coalesce(current_setting('app.actor_type', true), '');
  v_aid  text := coalesce(current_setting('app.actor_id', true), '');
BEGIN
  PERFORM fn_check_staff(v_staff);
  -- Nobody signed in (pgAdmin): act as this staff member for the call (see borrow_book), then put the settings back.
  IF v_type = '' THEN
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_staff::text, true);
  END IF;
  PERFORM fn_check_shift(v_staff);
  SELECT * INTO t FROM transaction WHERE transaction_id = p_transaction_id FOR UPDATE;
  IF NOT FOUND THEN PERFORM fn_rule('That loan does not exist.', 'LM002'); END IF;
  IF t.status NOT IN ('borrowed', 'overdue') THEN
    PERFORM fn_rule(format('This loan is already %s.', t.status));
  END IF;
  IF p_condition IS NULL OR p_condition NOT IN ('good', 'damaged', 'lost') THEN
    PERFORM fn_rule('Choose the condition: good, damaged or lost.');
  END IF;
  IF p_condition = 'damaged' AND (p_damage_amount IS NULL OR p_damage_amount < 0) THEN
    PERFORM fn_rule('Enter the damage amount in pesos (0 or more).');
  END IF;

  SELECT b.replacement_cost INTO v_cost FROM book b WHERE b.book_id = t.book_id FOR UPDATE;
  v_days := greatest(current_date - t.due_date, 0);

  IF p_condition = 'lost' THEN
    UPDATE transaction SET status = 'lost' WHERE transaction_id = t.transaction_id;
    UPDATE book SET copies_total = copies_total - 1 WHERE book_id = t.book_id;  -- the copy was out, so available stays
    INSERT INTO fine (transaction_id, fine_type, amount) VALUES (t.transaction_id, 'lost', v_cost)
    RETURNING fine_id INTO v_fine;
  ELSE
    UPDATE transaction SET status = 'returned', date_returned = current_date WHERE transaction_id = t.transaction_id;
    UPDATE book SET copies_available = copies_available + 1 WHERE book_id = t.book_id;
    IF p_condition = 'damaged' AND p_damage_amount > 0 THEN
      INSERT INTO fine (transaction_id, fine_type, amount) VALUES (t.transaction_id, 'damaged', round(p_damage_amount, 2))
      RETURNING fine_id INTO v_fine;
    END IF;
  END IF;

  IF v_days > 0 THEN
    INSERT INTO fine (transaction_id, fine_type, amount)
    VALUES (t.transaction_id, 'overdue', round(v_days * fn_setting_num('fine_per_day', 10), 2))
    ON CONFLICT (transaction_id) WHERE fine_type = 'overdue' DO NOTHING
    RETURNING fine_id INTO v_extra;
    v_fine := coalesce(v_fine, v_extra);
  END IF;
  PERFORM set_config('app.actor_type', v_type, true), set_config('app.actor_id', v_aid, true);
  p_fine_id := v_fine;
END $$;

-- mark_overdue_transactions: every 'borrowed' loan past its due date becomes 'overdue'. Returns how many changed.
-- The system is the actor, so the audit rows say so (whoever was acting is put back afterwards).
CREATE OR REPLACE FUNCTION mark_overdue_transactions() RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  v_type text := coalesce(current_setting('app.actor_type', true), '');
  v_id   text := coalesce(current_setting('app.actor_id', true), '');
  v_n    int;
BEGIN
  PERFORM set_config('app.actor_type', 'system', true), set_config('app.actor_id', '', true);
  UPDATE transaction SET status = 'overdue' WHERE status = 'borrowed' AND due_date < current_date;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  PERFORM set_config('app.actor_type', v_type, true), set_config('app.actor_id', v_id, true);
  RETURN v_n;
END $$;

-- delete_wrong_transaction: remove a loan that was entered by mistake. The one place a loan can be deleted, and only
-- while it is not history: an admin, a loan that is still out (not returned, not lost) and has no fine. The copy goes back
-- on the shelf (copies_available + 1), the request it came from (if any) is cancelled with a note, and the audit trail
-- keeps the whole deleted row with the admin as the actor, so nothing disappears without a trace.
CREATE OR REPLACE PROCEDURE delete_wrong_transaction(p_transaction_id int, p_staff_id int DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  v_staff int := fn_acting_staff(p_staff_id);
  t       transaction%ROWTYPE;
  v_type  text := coalesce(current_setting('app.actor_type', true), '');
  v_id    text := coalesce(current_setting('app.actor_id', true), '');
BEGIN
  -- Nobody signed in (pgAdmin): act as this staff member from the start, before the first read, or row level security
  -- hides the loan from this routine ("does not exist"). The settings are put back at the end.
  IF v_type = '' THEN
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_staff::text, true);
  END IF;
  PERFORM fn_check_staff(v_staff, true);
  PERFORM fn_check_shift(v_staff);
  SELECT * INTO t FROM transaction x WHERE x.transaction_id = p_transaction_id FOR UPDATE;
  IF NOT FOUND THEN
    PERFORM fn_rule('That loan does not exist.', 'LM002');
  END IF;
  IF t.status IN ('returned', 'lost') THEN
    PERFORM fn_rule(format('This loan is already %s. A finished loan is history and stays.', t.status));
  END IF;
  IF EXISTS (SELECT 1 FROM fine f WHERE f.transaction_id = t.transaction_id) THEN
    PERFORM fn_rule('This loan has a fine, so it is part of the money history and cannot be deleted.');
  END IF;

  PERFORM 1 FROM book b WHERE b.book_id = t.book_id FOR UPDATE;
  UPDATE book SET copies_available = copies_available + 1 WHERE book_id = t.book_id;
  UPDATE book_request
     SET status = 'cancelled', date_decided = now(), decided_by_id = v_staff, decision_note = 'The loan was removed as a mistake'
   WHERE request_id = t.request_id AND status = 'fulfilled';

  -- Whoever calls this (the site, or pgAdmin with no actor set), the delete is recorded as this admin's.
  PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_staff::text, true);
  DELETE FROM transaction WHERE transaction_id = t.transaction_id;
  PERFORM set_config('app.actor_type', v_type, true), set_config('app.actor_id', v_id, true);
END $$;
