-- tests.sql: checks the library rules in the database. Each check prints one PASS or FAIL line.
--
-- It changes data, so it refuses to run on anything but a scratch copy whose name contains "test".
-- Run it with:   powershell -ExecutionPolicy Bypass -File database\run_tests.ps1
--          or:   bash database/run_tests.sh
-- Both rebuild the scratch database lms2_test from the numbered SQL files, then run this file there.
-- Afterwards, SELECT * FROM lms.audit_logs in lms2_test shows who did what during the tests.
\set ON_ERROR_STOP on
SET client_min_messages = warning;
SET search_path = lms, public;
SET TIME ZONE 'Asia/Manila';

DO $$
BEGIN
  IF current_database() !~ 'test' THEN
    RAISE EXCEPTION 'tests.sql changes data. Run it on a scratch copy (database\run_tests.ps1), not on %.', current_database();
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- Test harness
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE t_result (n int PRIMARY KEY, name text NOT NULL, pass boolean NOT NULL, detail text);
CREATE TEMP TABLE t_ctx (key text PRIMARY KEY, id int NOT NULL);
CREATE TEMP TABLE t_meta AS SELECT (SELECT coalesce(max(audit_id), 0) FROM lms.audit_logs) AS audit_from;

-- Act as someone: the same two settings PHP's db_tx() sets.
CREATE FUNCTION pg_temp.act(p_type text, p_id int) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('app.actor_type', p_type, true), set_config('app.actor_id', coalesce(p_id::text, ''), true);
END $$;

CREATE FUNCTION pg_temp.id(p_key text) RETURNS int LANGUAGE sql AS $$
  SELECT id FROM t_ctx WHERE key = p_key
$$;

CREATE FUNCTION pg_temp.record(p_n int, p_name text, p_pass boolean, p_detail text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO t_result VALUES (p_n, p_name, coalesce(p_pass, false), p_detail)
  ON CONFLICT (n) DO UPDATE SET pass = excluded.pass, detail = excluded.detail;
END $$;

-- Walk-in loan and return through the two procedures the site calls (borrow_book, return_book): each hands back the new
-- id, as the routines they replaced did. The due date is the default one.
CREATE FUNCTION pg_temp.issue(p_student int, p_teacher int, p_book int, p_staff int) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v int;
BEGIN
  CALL lms.borrow_book(p_student, p_book, p_staff, NULL, v, p_teacher);
  RETURN v;
END $$;

CREATE FUNCTION pg_temp.give_back(p_transaction int, p_staff int, p_condition text, p_damage numeric DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v int;
BEGIN
  CALL lms.return_book(p_transaction, p_staff, p_condition, p_damage, v);
  RETURN v;
END $$;

CREATE FUNCTION pg_temp.new_student(p_key text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v int;
BEGIN
  INSERT INTO lms.student (first_name, last_name, course, year_level, email, password_hash)
  VALUES ('Test', upper(p_key), 'BS Information Technology', 2, p_key || '.' || txid_current() || '@test.example', '!')
  RETURNING student_id INTO v;
  INSERT INTO t_ctx VALUES (p_key, v) ON CONFLICT (key) DO UPDATE SET id = excluded.id;
  RETURN v;
END $$;

CREATE FUNCTION pg_temp.new_book(p_key text, p_copies int, p_cost numeric) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v int;
BEGIN
  INSERT INTO lms.book (title, author, category, copies_total, copies_available, replacement_cost, added_by_id)
  VALUES ('Test book ' || p_key, 'Test Author', 'Testing', p_copies, p_copies, p_cost, pg_temp.id('admin'))
  RETURNING book_id INTO v;
  RETURN v;
END $$;

CREATE FUNCTION pg_temp.avail(p_book int) RETURNS int LANGUAGE sql AS $$
  SELECT copies_available FROM lms.book WHERE book_id = p_book
$$;

-- Fixture staff (created by the system, like the seed).
DO $$
DECLARE v int;
BEGIN
  INSERT INTO staff (first_name, last_name, email, password_hash, position)
  VALUES ('Test', 'Admin', 'test.admin.' || txid_current() || '@test.example', '!', 'admin') RETURNING staff_id INTO v;
  INSERT INTO t_ctx VALUES ('admin', v);
  INSERT INTO staff (first_name, last_name, email, password_hash, position)
  VALUES ('Test', 'Librarian', 'test.librarian.' || txid_current() || '@test.example', '!', 'librarian') RETURNING staff_id INTO v;
  INSERT INTO t_ctx VALUES ('librarian', v);
END $$;

-- ---------------------------------------------------------------------------
-- 1. approve reserves a copy; reject does not
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_s1 int; v_s2 int; v_b int; v_r1 int; v_r2 int; v_after_approve int; v_after_reject int; v_msgs int;
BEGIN
  v_s1 := pg_temp.new_student('t1a');
  v_s2 := pg_temp.new_student('t1b');
  v_b := pg_temp.new_book('t1', 3, 500);
  PERFORM pg_temp.act('student', v_s1);  v_r1 := fn_create_request(v_s1, NULL, v_b);
  PERFORM pg_temp.act('student', v_s2);  v_r2 := fn_create_request(v_s2, NULL, v_b);
  PERFORM pg_temp.act('staff', v_lib);
  PERFORM fn_approve_request(v_r1, v_lib, current_date + 1, '09:00', 'Approved', 'Please pick it up tomorrow.');
  v_after_approve := pg_temp.avail(v_b);
  PERFORM fn_reject_request(v_r2, v_lib, 'All copies on loan', 'Not available', 'Sorry, all copies are out.');
  v_after_reject := pg_temp.avail(v_b);
  SELECT count(*) INTO v_msgs FROM message WHERE request_id IN (v_r1, v_r2);
  PERFORM pg_temp.record(1, 'approve reserves a copy; reject does not',
    v_after_approve = 2 AND v_after_reject = 2 AND v_msgs = 2,
    format('available after approve %s (want 2), after reject %s (want 2), messages %s (want 2)', v_after_approve, v_after_reject, v_msgs));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(1, 'approve reserves a copy; reject does not', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 2. cancelling an approved request gives the copy back
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_s int; v_b int; v_r int; v_mid int; v_end int; v_status text; v_notes int;
BEGIN
  v_s := pg_temp.new_student('t2');
  v_b := pg_temp.new_book('t2', 2, 500);
  PERFORM pg_temp.act('student', v_s);  v_r := fn_create_request(v_s, NULL, v_b);
  PERFORM pg_temp.act('staff', v_lib);
  PERFORM fn_approve_request(v_r, v_lib, current_date, '10:00', 'Approved', 'Pick it up today.');
  v_mid := pg_temp.avail(v_b);
  PERFORM fn_cancel_request(v_r, 'staff', v_lib, 'Shelf audit this week.');
  v_end := pg_temp.avail(v_b);
  SELECT status INTO v_status FROM book_request WHERE request_id = v_r;
  SELECT count(*) INTO v_notes FROM message WHERE request_id = v_r AND kind = 'general';
  PERFORM pg_temp.record(2, 'cancelling an approved request gives the copy back',
    v_mid = 1 AND v_end = 2 AND v_status = 'cancelled' AND v_notes = 1,
    format('available %s -> %s (want 1 -> 2), status %s, cancel messages %s (want 1)', v_mid, v_end, v_status, v_notes));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(2, 'cancelling an approved request gives the copy back', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 3. issue after approve does not change copies again
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_s int; v_b int; v_r int; v_t int; v_before int; v_after int; v_status text; v_due date;
BEGIN
  v_s := pg_temp.new_student('t3');
  v_b := pg_temp.new_book('t3', 2, 500);
  PERFORM pg_temp.act('student', v_s);  v_r := fn_create_request(v_s, NULL, v_b);
  PERFORM pg_temp.act('staff', v_lib);
  PERFORM fn_approve_request(v_r, v_lib, current_date, '10:00', 'Approved', 'Pick it up today.');
  v_before := pg_temp.avail(v_b);
  v_t := fn_issue_book(v_r, v_lib);
  v_after := pg_temp.avail(v_b);
  SELECT status INTO v_status FROM book_request WHERE request_id = v_r;
  SELECT due_date INTO v_due FROM transaction WHERE transaction_id = v_t;
  PERFORM pg_temp.record(3, 'issue after approve does not change copies again',
    v_before = 1 AND v_after = 1 AND v_status = 'fulfilled' AND v_due = current_date + fn_setting_int('loan_days_student', 14),
    format('available %s -> %s (want 1 -> 1), request %s (want fulfilled), due %s', v_before, v_after, v_status, v_due));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(3, 'issue after approve does not change copies again', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 4. a second open request for the same book is refused
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_s int; v_b int; v_refused boolean := false; v_msg text;
BEGIN
  v_s := pg_temp.new_student('t4');
  v_b := pg_temp.new_book('t4', 2, 500);
  PERFORM pg_temp.act('student', v_s);
  PERFORM fn_create_request(v_s, NULL, v_b);
  BEGIN
    PERFORM fn_create_request(v_s, NULL, v_b);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN
    v_refused := true; v_msg := SQLERRM;
  END;
  PERFORM pg_temp.record(4, 'a second open request for the same book is refused', v_refused,
    coalesce('refused with: ' || v_msg, 'the second request was accepted'));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(4, 'a second open request for the same book is refused', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 5. a borrower with an unpaid fine or an overdue loan cannot request
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_s int; v_b1 int; v_b2 int; v_t int; v_overdue_msg text; v_fine_msg text;
BEGIN
  v_s := pg_temp.new_student('t5');
  v_b1 := pg_temp.new_book('t5a', 2, 500);
  v_b2 := pg_temp.new_book('t5b', 2, 500);
  PERFORM pg_temp.act('staff', v_lib);
  v_t := pg_temp.issue(v_s, NULL, v_b1, v_lib);
  -- Test setup: pretend the loan started 17 days ago and was due 3 days ago.
  UPDATE transaction SET date_borrowed = current_date - 17, due_date = current_date - 3 WHERE transaction_id = v_t;

  PERFORM pg_temp.act('student', v_s);
  BEGIN
    PERFORM fn_create_request(v_s, NULL, v_b2);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_overdue_msg := SQLERRM;
  END;

  PERFORM pg_temp.act('staff', v_lib);
  PERFORM pg_temp.give_back(v_t, v_lib, 'good', NULL);  -- returned late, so an overdue fine is created

  PERFORM pg_temp.act('student', v_s);
  BEGIN
    PERFORM fn_create_request(v_s, NULL, v_b2);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_fine_msg := SQLERRM;
  END;

  PERFORM pg_temp.record(5, 'a borrower with an unpaid fine or an overdue loan cannot request',
    v_overdue_msg LIKE '%overdue book%' AND v_fine_msg LIKE '%unpaid fine%',
    format('overdue: %s | fine: %s', coalesce(v_overdue_msg, 'not refused'), coalesce(v_fine_msg, 'not refused')));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(5, 'a borrower with an unpaid fine or an overdue loan cannot request', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 6. the borrowing limit is enforced
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_old text := fn_setting('max_loans_student');
  v_s int; v_b1 int; v_b2 int; v_b3 int; v_msg text;
BEGIN
  -- Test setup: a limit of 2 keeps the test short. Restored below.
  INSERT INTO library_setting (setting_key, setting_value, description) VALUES ('max_loans_student', '2', 'test')
  ON CONFLICT (setting_key) DO UPDATE SET setting_value = '2';
  v_s := pg_temp.new_student('t6');
  v_b1 := pg_temp.new_book('t6a', 2, 500);
  v_b2 := pg_temp.new_book('t6b', 2, 500);
  v_b3 := pg_temp.new_book('t6c', 2, 500);
  PERFORM pg_temp.act('student', v_s);
  PERFORM fn_create_request(v_s, NULL, v_b1);
  PERFORM fn_create_request(v_s, NULL, v_b2);
  BEGIN
    PERFORM fn_create_request(v_s, NULL, v_b3);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_msg := SQLERRM;
  END;
  PERFORM pg_temp.act('system', NULL);
  IF v_old IS NULL THEN
    DELETE FROM library_setting WHERE setting_key = 'max_loans_student';
  ELSE
    UPDATE library_setting SET setting_value = v_old WHERE setting_key = 'max_loans_student';
  END IF;
  PERFORM pg_temp.record(6, 'the borrowing limit is enforced', v_msg LIKE '%borrowing limit%',
    coalesce('third request refused with: ' || v_msg, 'the third request was accepted'));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(6, 'the borrowing limit is enforced', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 7. return late creates the right overdue fine; return lost reduces copies_total
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_sa int; v_sb int; v_ba int; v_bb int; v_t1 int; v_t2 int;
  v_fine numeric; v_want numeric; v_total int; v_avail int; v_lost numeric; v_status text;
BEGIN
  v_sa := pg_temp.new_student('t7a');
  v_sb := pg_temp.new_student('t7b');
  v_ba := pg_temp.new_book('t7a', 2, 800);
  v_bb := pg_temp.new_book('t7b', 3, 1250.50);
  PERFORM pg_temp.act('staff', v_lib);

  v_t1 := pg_temp.issue(v_sa, NULL, v_ba, v_lib);
  UPDATE transaction SET date_borrowed = current_date - 18, due_date = current_date - 4 WHERE transaction_id = v_t1;
  PERFORM pg_temp.give_back(v_t1, v_lib, 'good', NULL);
  SELECT amount INTO v_fine FROM fine WHERE transaction_id = v_t1 AND fine_type = 'overdue';
  v_want := 4 * fn_setting_num('fine_per_day', 10);

  v_t2 := pg_temp.issue(v_sb, NULL, v_bb, v_lib);
  PERFORM pg_temp.give_back(v_t2, v_lib, 'lost', NULL);
  SELECT copies_total, copies_available INTO v_total, v_avail FROM book WHERE book_id = v_bb;
  SELECT amount INTO v_lost FROM fine WHERE transaction_id = v_t2 AND fine_type = 'lost';
  SELECT status INTO v_status FROM transaction WHERE transaction_id = v_t2;

  PERFORM pg_temp.record(7, 'return late creates the right overdue fine; return lost reduces copies_total',
    v_fine = v_want AND v_total = 2 AND v_avail = 2 AND v_lost = 1250.50 AND v_status = 'lost',
    format('overdue fine %s (want %s); lost: total %s (want 2), available %s (want 2), fine %s (want 1250.50), status %s',
           v_fine, v_want, v_total, v_avail, v_lost, v_status));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(7, 'return late creates the right overdue fine; return lost reduces copies_total', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 8. an expired reservation gives the copy back and sends a message
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_s int; v_b int; v_r int; v_mid int; v_end int; v_status text; v_sys int;
BEGIN
  v_s := pg_temp.new_student('t8');
  v_b := pg_temp.new_book('t8', 2, 500);
  PERFORM pg_temp.act('student', v_s);  v_r := fn_create_request(v_s, NULL, v_b);
  PERFORM pg_temp.act('staff', v_lib);
  PERFORM fn_approve_request(v_r, v_lib, current_date, '09:00', 'Approved', 'Pick it up today.');
  v_mid := pg_temp.avail(v_b);
  -- Test setup: the pickup window ended yesterday.
  UPDATE book_request SET pickup_date = current_date - 3, pickup_deadline = current_date - 1 WHERE request_id = v_r;
  CALL sp_expire_reservations();
  v_end := pg_temp.avail(v_b);
  SELECT status INTO v_status FROM book_request WHERE request_id = v_r;
  SELECT count(*) INTO v_sys FROM message WHERE request_id = v_r AND sender_staff_id IS NULL AND recipient_student_id = v_s;
  PERFORM pg_temp.record(8, 'an expired reservation gives the copy back and sends a message',
    v_mid = 1 AND v_end = 2 AND v_status = 'expired' AND v_sys = 1,
    format('available %s -> %s (want 1 -> 2), status %s, system messages %s (want 1)', v_mid, v_end, v_status, v_sys));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(8, 'an expired reservation gives the copy back and sends a message', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 9. a user with history cannot be deleted; deactivation is blocked while loans are open
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_admin int := pg_temp.id('admin');
  v_lib int := pg_temp.id('librarian');
  v_del_msg text; v_deact_msg text; v_lib_msg text; v_clean int; v_gone boolean;
BEGIN
  PERFORM pg_temp.act('staff', v_admin);
  BEGIN
    PERFORM fn_delete_user('student', pg_temp.id('t1a'), v_admin);  -- has a request and a message
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_del_msg := SQLERRM;
  END;
  BEGIN
    PERFORM fn_set_user_active('student', pg_temp.id('t3'), false, v_admin);  -- has a book out (test 3)
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_deact_msg := SQLERRM;
  END;
  -- Someone with no history can be deleted by an admin, but not by a librarian.
  v_clean := pg_temp.new_student('t9');
  PERFORM pg_temp.act('staff', v_lib);
  BEGIN
    PERFORM fn_delete_user('student', v_clean, v_lib);
  EXCEPTION WHEN SQLSTATE 'LM004' THEN v_lib_msg := SQLERRM;
  END;
  PERFORM pg_temp.act('staff', v_admin);
  PERFORM fn_delete_user('student', v_clean, v_admin);
  v_gone := NOT EXISTS (SELECT 1 FROM student WHERE student_id = v_clean);

  PERFORM pg_temp.record(9, 'a user with history cannot be deleted; deactivation is blocked while loans are open',
    v_del_msg LIKE '%history%' AND v_deact_msg LIKE '%1 borrowed book%' AND v_lib_msg IS NOT NULL AND v_gone,
    format('delete: %s | deactivate: %s | librarian delete: %s | clean user deleted: %s',
           coalesce(v_del_msg, 'not blocked'), coalesce(v_deact_msg, 'not blocked'), coalesce(v_lib_msg, 'not blocked'), v_gone));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(9, 'a user with history cannot be deleted; deactivation is blocked while loans are open', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 10. every change above leaves an audit_logs row with the right actor
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_from bigint := (SELECT audit_from FROM t_meta);
  v_lib int := pg_temp.id('librarian');
  v_approved int; v_member_inserts int; v_member_wrong int; v_loans int; v_fines int; v_system int; v_hash_rows int;
  v_pw_detail jsonb;
BEGIN
  -- A password change is logged without the hash.
  PERFORM pg_temp.act('staff', v_lib);
  UPDATE student SET password_hash = '$2y$10$abcdefghijklmnopqrstuv' WHERE student_id = pg_temp.id('t2');
  SELECT detail INTO v_pw_detail FROM audit_logs
   WHERE audit_id > v_from AND table_name = 'student' AND record_id = pg_temp.id('t2')::text AND action = 'update'
   ORDER BY audit_id DESC LIMIT 1;

  SELECT count(*) INTO v_approved FROM audit_logs
   WHERE audit_id > v_from AND table_name = 'book_request' AND actor_type = 'staff' AND actor_id = v_lib
     AND detail -> 'status' ->> 'new' = 'approved';
  SELECT count(*), count(*) FILTER (WHERE actor_id IS DISTINCT FROM (detail ->> 'student_id')::int)
    INTO v_member_inserts, v_member_wrong FROM audit_logs
   WHERE audit_id > v_from AND table_name = 'book_request' AND action = 'insert' AND actor_type = 'student';
  SELECT count(*) INTO v_loans FROM audit_logs
   WHERE audit_id > v_from AND table_name = 'transaction' AND action = 'insert' AND actor_type = 'staff' AND actor_id = v_lib;
  SELECT count(*) INTO v_fines FROM audit_logs
   WHERE audit_id > v_from AND table_name = 'fine' AND action = 'insert' AND actor_type = 'staff' AND actor_id = v_lib;
  SELECT count(*) INTO v_system FROM audit_logs
   WHERE audit_id > v_from AND table_name = 'book_request' AND actor_type = 'system' AND actor_id IS NULL
     AND detail -> 'status' ->> 'new' = 'expired';
  SELECT count(*) INTO v_hash_rows FROM audit_logs
   WHERE detail::text LIKE '%password_hash%' OR detail::text LIKE '%$2y$%';

  PERFORM pg_temp.record(10, 'every change above leaves an audit_logs row with the right actor',
    v_approved >= 3 AND v_member_inserts >= 8 AND v_member_wrong = 0 AND v_loans >= 4 AND v_fines >= 3
      AND v_system >= 1 AND v_hash_rows = 0 AND (v_pw_detail ->> 'password_changed') = 'true',
    format('approvals by librarian %s, member requests %s (wrong actor %s), loans %s, fines %s, system expiries %s, rows with a hash %s, password change detail %s',
           v_approved, v_member_inserts, v_member_wrong, v_loans, v_fines, v_system, v_hash_rows, v_pw_detail));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(10, 'every change above leaves an audit_logs row with the right actor', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 11. the app role cannot bypass the routines (05_roles.sql)
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_book int := (SELECT min(book_id) FROM book);
  v_copies text := 'allowed'; v_delete text := 'allowed'; v_active text := 'allowed'; v_ddl text := 'allowed';
  v_reads boolean; v_routine boolean; v_super boolean;
BEGIN
  SET LOCAL ROLE lms_app;
  BEGIN UPDATE book SET copies_available = 0 WHERE book_id = v_book;
  EXCEPTION WHEN insufficient_privilege THEN v_copies := 'blocked'; END;
  BEGIN DELETE FROM transaction WHERE false;
  EXCEPTION WHEN insufficient_privilege THEN v_delete := 'blocked'; END;
  BEGIN UPDATE student SET is_active = false WHERE false;
  EXCEPTION WHEN insufficient_privilege THEN v_active := 'blocked'; END;
  BEGIN CREATE TABLE lms.t_hack (x int);
  EXCEPTION WHEN insufficient_privilege THEN v_ddl := 'blocked'; END;
  v_reads := (SELECT total_titles >= 0 FROM v_dashboard_stats);
  v_routine := fn_setting_int('loan_days_student', 14) > 0;
  RESET ROLE;
  v_super := (SELECT rolsuper FROM pg_roles WHERE rolname = 'lms_app');
  PERFORM pg_temp.record(11, 'the app role cannot bypass the routines (copies, deletes, deactivation, DDL)',
    v_copies = 'blocked' AND v_delete = 'blocked' AND v_active = 'blocked' AND v_ddl = 'blocked' AND v_reads AND v_routine AND NOT v_super,
    format('update copies %s, delete loan %s, set is_active %s, create table %s, reads views %s, runs routines %s, superuser %s',
           v_copies, v_delete, v_active, v_ddl, v_reads, v_routine, v_super));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(11, 'the app role cannot bypass the routines (copies, deletes, deactivation, DDL)', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 12. the report role reads views only
-- ---------------------------------------------------------------------------
DO $$
DECLARE v_view boolean; v_detail boolean; v_table text := 'allowed';
BEGIN
  SET LOCAL ROLE lms_report;
  v_view := (SELECT count(*) = 1 FROM v_dashboard_stats);
  v_detail := (SELECT count(*) >= 0 FROM v_request_detail);
  BEGIN PERFORM 1 FROM student LIMIT 1;
  EXCEPTION WHEN insufficient_privilege THEN v_table := 'blocked'; END;
  RESET ROLE;
  PERFORM pg_temp.record(12, 'the report role reads views only', v_view AND v_detail AND v_table = 'blocked',
    format('dashboard view %s, request view %s, student table %s', v_view, v_detail, v_table));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(12, 'the report role reads views only', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 13. PUBLIC has no access to the data or the routines
-- ---------------------------------------------------------------------------
DO $$
DECLARE v_tables int; v_routines int; v_schema boolean;
BEGIN
  SELECT count(*) INTO v_tables FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = 'lms' AND c.relkind IN ('r', 'v') AND has_table_privilege('public', c.oid, 'SELECT');
  SELECT count(*) INTO v_routines FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = 'lms' AND has_function_privilege('public', p.oid, 'EXECUTE');
  v_schema := has_schema_privilege('public', 'lms', 'USAGE');
  PERFORM pg_temp.record(13, 'PUBLIC has no access to the data or the routines', v_tables = 0 AND v_routines = 0 AND NOT v_schema,
    format('tables/views readable by PUBLIC %s, routines runnable by PUBLIC %s, schema usage %s', v_tables, v_routines, v_schema));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(13, 'PUBLIC has no access to the data or the routines', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 14. the per-title copy limit (Step 15)
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_admin int := pg_temp.id('admin');
  v_lib int := pg_temp.id('librarian');
  v_b int; v_insert text; v_raise text; v_lib_msg text; v_lower text; v_limit int; v_total int;
  v_app_update text := 'allowed'; v_app_insert text := 'allowed';
BEGIN
  v_b := pg_temp.new_book('t14', 3, 500);
  -- A new title may not start with more copies than the default limit (5).
  BEGIN
    INSERT INTO book (title, author, category, copies_total, copies_available, replacement_cost, added_by_id)
    VALUES ('Too many copies', 'Test Author', 'Testing', 6, 6, 1, v_admin);
  EXCEPTION WHEN check_violation THEN v_insert := SQLERRM;
  END;
  PERFORM pg_temp.act('staff', v_lib);
  BEGIN PERFORM fn_set_copies_total(v_b, 6, v_lib);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_raise := SQLERRM; END;
  BEGIN PERFORM fn_set_copy_limit(v_b, 8, v_lib);
  EXCEPTION WHEN SQLSTATE 'LM004' THEN v_lib_msg := SQLERRM; END;
  -- The app role cannot choose a copy limit, neither when adding a book nor afterwards.
  SET LOCAL ROLE lms_app;
  BEGIN UPDATE book SET copy_limit = 50 WHERE book_id = v_b;
  EXCEPTION WHEN insufficient_privilege THEN v_app_update := 'blocked'; END;
  BEGIN
    INSERT INTO book (title, author, category, copies_total, copies_available, replacement_cost, added_by_id, copy_limit)
    VALUES ('Sneaky', 'Test Author', 'Testing', 1, 1, 1, v_admin, 50);
  EXCEPTION WHEN insufficient_privilege THEN v_app_insert := 'blocked'; END;
  RESET ROLE;
  -- An admin can raise the limit and then the copies; lowering below the copies is refused.
  PERFORM pg_temp.act('staff', v_admin);
  PERFORM fn_set_copy_limit(v_b, 8, v_admin);
  PERFORM fn_set_copies_total(v_b, 7, v_admin);
  SELECT copy_limit, copies_total INTO v_limit, v_total FROM book WHERE book_id = v_b;
  BEGIN PERFORM fn_set_copy_limit(v_b, 2, v_admin);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_lower := SQLERRM; END;
  PERFORM pg_temp.record(14, 'copies above the limit are refused; only an admin changes the limit, never below the copies',
    v_insert LIKE '%ck_book_within_limit%' AND v_raise LIKE '%at most 5 copies%' AND v_lib_msg IS NOT NULL
      AND v_app_update = 'blocked' AND v_app_insert = 'blocked' AND v_limit = 8 AND v_total = 7 AND v_lower LIKE '%Remove 5 copies first%',
    format('insert: %s | raise: %s | librarian: %s | app update %s, app insert %s | admin result %s of %s | lower: %s',
           coalesce(v_insert, 'not refused'), coalesce(v_raise, 'not refused'), coalesce(v_lib_msg, 'not refused'),
           v_app_update, v_app_insert, v_total, v_limit, coalesce(v_lower, 'not refused')));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(14, 'copies above the limit are refused; only an admin changes the limit, never below the copies', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- Step 16 helpers: a value shaped like password_hash() output, and a 64-character hex token hash.
-- ---------------------------------------------------------------------------
CREATE FUNCTION pg_temp.fake_hash(p_seed text) RETURNS text LANGUAGE sql AS $$
  SELECT '$2y$10$' || left(translate(encode(sha256(p_seed::bytea), 'base64') || repeat('x', 53), '+=', './'), 53)
$$;
CREATE FUNCTION pg_temp.tok(p_seed text) RETURNS text LANGUAGE sql AS $$
  SELECT encode(sha256(p_seed::bytea), 'hex')
$$;

-- ---------------------------------------------------------------------------
-- 15. sign-up: one email per person across the three tables, never staff, only real hashes
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_email text := 'signup.' || txid_current() || '@test.example';
  v_id int; v_dup_member text; v_dup_teacher text; v_dup_staff text; v_staff text; v_hash text; v_year text;
  v_row record; v_ip_limit text;
BEGIN
  v_id := fn_register_member('student', 'Sid', NULL, 'Signup', v_email, pg_temp.fake_hash('a'),
                             'BS Information Technology', 2, NULL, NULL, NULL);
  INSERT INTO t_ctx VALUES ('signup_student', v_id);
  SELECT * INTO v_row FROM student WHERE student_id = v_id;
  -- The same email again, as a teacher, in capitals, and an email a staff member already has.
  BEGIN PERFORM fn_register_member('student', 'Dup', NULL, 'Again', v_email, pg_temp.fake_hash('b'), 'BSIT', 1, NULL, NULL, NULL);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_dup_member := SQLERRM; END;
  BEGIN PERFORM fn_register_member('teacher', 'Dup', NULL, 'Teacher', upper(v_email), pg_temp.fake_hash('c'), NULL, NULL, 'IT', NULL, NULL);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_dup_teacher := SQLERRM; END;
  BEGIN PERFORM fn_register_member('teacher', 'Dup', NULL, 'Staff', (SELECT email FROM staff WHERE staff_id = pg_temp.id('admin')),
                                   pg_temp.fake_hash('d'), NULL, NULL, 'IT', NULL, NULL);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_dup_staff := SQLERRM; END;
  BEGIN PERFORM fn_register_member('staff', 'Sneaky', NULL, 'Staff', 'x' || v_email, pg_temp.fake_hash('e'), NULL, NULL, 'IT', NULL, NULL);
  EXCEPTION WHEN SQLSTATE 'LM004' THEN v_staff := SQLERRM; END;
  BEGIN PERFORM fn_register_member('student', 'Plain', NULL, 'Text', 'y' || v_email, 'hunter22', 'BSIT', 1, NULL, NULL, NULL);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_hash := SQLERRM; END;
  BEGIN PERFORM fn_register_member('student', 'Year', NULL, 'Seven', 'z' || v_email, pg_temp.fake_hash('f'), 'BSIT', 7, NULL, NULL, NULL);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_year := SQLERRM; END;
  -- Five sign-ups from one address in an hour are fine; the sixth is refused.
  FOR i IN 1..6 LOOP
    BEGIN
      PERFORM fn_register_member('teacher', 'Ip', NULL, 'Limit' || i, 'ip' || i || '.' || v_email, pg_temp.fake_hash('ip' || i),
                                 NULL, NULL, 'IT', NULL, '10.15.0.1');
    EXCEPTION WHEN SQLSTATE 'LM001' THEN v_ip_limit := i || ': ' || SQLERRM; END;
  END LOOP;
  PERFORM pg_temp.record(15, 'sign-up refuses a used email (any table), staff accounts, non-hashes and a 6th sign-up per IP per hour',
    v_row.is_active AND NOT v_row.must_change_password AND v_dup_member LIKE '%already has an account%'
      AND v_dup_teacher LIKE '%already has an account%' AND v_dup_staff LIKE '%already has an account%'
      AND v_staff LIKE '%only for students and teachers%' AND v_hash LIKE '%password_hash()%' AND v_year IS NOT NULL
      AND v_ip_limit LIKE '6:%Too many accounts%',
    format('active %s must_change %s | dup member: %s | dup teacher: %s | dup staff: %s | staff: %s | hash: %s | year 7: %s | ip: %s',
           v_row.is_active, v_row.must_change_password, coalesce(v_dup_member, 'not refused'), coalesce(v_dup_teacher, 'not refused'),
           coalesce(v_dup_staff, 'not refused'), coalesce(v_staff, 'not refused'), coalesce(v_hash, 'not refused'),
           coalesce(v_year, 'not refused'), coalesce(v_ip_limit, 'not refused')));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(15, 'sign-up refuses a used email (any table), staff accounts, non-hashes and a 6th sign-up per IP per hour', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 16. sign-in lock-out: 5 failures lock the EMAIL (the address needs 20, check 44); the 6th try gets no account data
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_id int := pg_temp.id('signup_student');
  v_email text := (SELECT email FROM student WHERE student_id = v_id);
  v_before record; v_after4 record; v_after5 record; v_other_email record; v_other_ip record; v_staff_side record;
  v_login_ok boolean; v_forged text;
BEGIN
  SELECT * INTO v_before FROM fn_login_lookup(upper(v_email), '10.16.0.1', 'member');
  -- A correct sign-in is recorded with an audit row 'login', and sign-out with 'logout'.
  PERFORM fn_record_login(v_email, '10.16.0.1', 'member', true, 'student', v_id);
  PERFORM fn_logout('student', v_id);
  -- Forged success for someone else's account is refused.
  BEGIN PERFORM fn_record_login(v_email, '10.16.0.1', 'member', true, 'teacher', v_id);
  EXCEPTION WHEN SQLSTATE 'LM004' THEN v_forged := SQLERRM; END;
  -- now() is the same all through this test, so move the success a minute back: failures count only after it.
  UPDATE login_attempt SET attempted_at = now() - interval '1 minute' WHERE email = v_email AND success;
  FOR i IN 1..4 LOOP PERFORM fn_record_login(v_email, '10.16.0.2', 'member', false); END LOOP;
  SELECT * INTO v_after4 FROM fn_login_lookup(v_email, '10.16.0.3', 'member');
  PERFORM fn_record_login(v_email, '10.16.0.2', 'member', false);
  SELECT * INTO v_after5 FROM fn_login_lookup(v_email, '10.16.0.3', 'member');      -- same email, new IP: locked
  SELECT * INTO v_other_email FROM fn_login_lookup('nobody.' || v_email, '10.16.0.2', 'member');  -- same IP, another email: 5 failures do not lock the address
  SELECT * INTO v_other_ip FROM fn_login_lookup((SELECT email FROM staff WHERE staff_id = pg_temp.id('admin')), '10.16.0.9', 'staff');
  SELECT * INTO v_staff_side FROM fn_login_lookup(v_email, '10.16.0.9', 'staff');
  v_login_ok := v_before.user_type = 'student' AND v_before.user_id = v_id AND v_before.password_hash LIKE '$2y$%' AND NOT v_before.locked;
  PERFORM pg_temp.record(16, 'five failed sign-ins lock the email for 15 minutes, not the whole IP address; the 6th try is refused',
    v_login_ok AND v_forged IS NOT NULL AND v_after4.tries_left = 1 AND NOT v_after4.locked
      AND v_after5.locked AND v_after5.password_hash IS NULL AND v_after5.user_id IS NULL AND v_after5.lock_minutes = 15
      AND NOT v_other_email.locked AND v_other_email.tries_left = 5 AND NOT v_other_ip.locked AND v_other_ip.role = 'admin' AND v_staff_side.locked,
    format('lookup ok %s | forged: %s | after 4: locked %s, tries left %s | after 5: locked %s, hash returned %s | same IP, another email: locked %s, tries left %s (want false, 5) | other staff: %s | staff tab same email: %s',
           v_login_ok, coalesce(v_forged, 'not refused'), v_after4.locked, v_after4.tries_left, v_after5.locked,
           v_after5.password_hash IS NOT NULL, v_other_email.locked, v_other_email.tries_left, v_other_ip.locked, v_staff_side.locked));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(16, 'five failed sign-ins lock the email for 15 minutes, not the whole IP address; the 6th try is refused', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 17. forgot password: a link works once, for 30 minutes, and only for an active account
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_id int := pg_temp.id('signup_student');
  v_email text := (SELECT email FROM student WHERE student_id = v_id);
  v_t1 text := pg_temp.tok('t17-1'); v_t2 text := pg_temp.tok('t17-2'); v_t3 text := pg_temp.tok('t17-3');
  v_req record; v_check record; v_done record; v_unknown int; v_inactive int; v_reuse text; v_expired text;
  v_t2_after int; v_minutes numeric; v_hash_ok boolean; v_open_limit int; v_ip_limit int; v_inactive_id int;
BEGIN
  SELECT * INTO v_req FROM fn_request_password_reset(upper(v_email), '10.17.0.1', v_t1);
  SELECT round(extract(epoch FROM expires_at - requested_at) / 60) INTO v_minutes FROM password_reset WHERE token_hash = v_t1;
  PERFORM fn_request_password_reset(v_email, '10.17.0.1', v_t2);
  SELECT * INTO v_check FROM fn_check_reset_token(v_t1);
  SELECT * INTO v_done FROM fn_reset_password(v_t1, pg_temp.fake_hash('new t17'));
  v_hash_ok := (SELECT password_hash = pg_temp.fake_hash('new t17') AND NOT must_change_password FROM student WHERE student_id = v_id);
  BEGIN PERFORM fn_reset_password(v_t1, pg_temp.fake_hash('again'));
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_reuse := SQLERRM; END;
  SELECT count(*) INTO v_t2_after FROM fn_check_reset_token(v_t2);          -- the other open link died with the reset
  -- An expired link is refused.
  PERFORM fn_request_password_reset(v_email, '10.17.0.2', v_t3);
  UPDATE password_reset SET requested_at = now() - interval '1 hour', expires_at = now() - interval '30 minutes' WHERE token_hash = v_t3;
  BEGIN PERFORM fn_reset_password(v_t3, pg_temp.fake_hash('late'));
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_expired := SQLERRM; END;
  -- Unknown and inactive emails get no row and no error.
  SELECT count(*) INTO v_unknown FROM fn_request_password_reset('nobody.' || v_email, '10.17.0.3', pg_temp.tok('t17-unknown'));
  v_inactive_id := fn_register_member('student', 'In', NULL, 'Active', 'inactive.' || v_email, pg_temp.fake_hash('in'), 'BSIT', 1, NULL, NULL, NULL);
  UPDATE student SET is_active = false WHERE student_id = v_inactive_id;
  SELECT count(*) INTO v_inactive FROM fn_request_password_reset('inactive.' || v_email, '10.17.0.3', pg_temp.tok('t17-inactive'));
  -- At most 3 open links per account: the 4th quietly gives nothing.
  FOR i IN 1..4 LOOP
    SELECT count(*) INTO v_open_limit FROM fn_request_password_reset(v_email, ('10.17.1.' || i)::inet, pg_temp.tok('t17-open' || i));
  END LOOP;
  -- At most 5 links per IP address per hour (two accounts, one address).
  FOR i IN 1..6 LOOP
    SELECT count(*) INTO v_ip_limit
      FROM fn_request_password_reset(CASE WHEN i <= 3 THEN (SELECT email FROM staff WHERE staff_id = pg_temp.id('librarian'))
                                          ELSE (SELECT email FROM staff WHERE staff_id = pg_temp.id('admin')) END,
                                     '10.17.2.1', pg_temp.tok('t17-ip' || i));
  END LOOP;
  PERFORM pg_temp.record(17, 'a reset link works once for 30 minutes, kills the other links, and reveals nothing for unknown emails',
    v_req.user_type = 'student' AND v_req.user_id = v_id AND v_minutes = 30 AND v_check.user_id = v_id AND v_done.email = v_email
      AND v_hash_ok AND v_reuse LIKE '%expired or was already used%' AND v_t2_after = 0 AND v_expired LIKE '%expired or was already used%'
      AND v_unknown = 0 AND v_inactive = 0 AND v_open_limit = 0 AND v_ip_limit = 0,
    format('request %s/%s, %s minutes | check %s | reset to %s, hash stored %s | reuse: %s | other link left %s | expired: %s | unknown %s, inactive %s | 4th open %s | 6th from IP %s',
           v_req.user_type, v_req.user_id, v_minutes, v_check.user_id, v_done.email, v_hash_ok, coalesce(v_reuse, 'not refused'),
           v_t2_after, coalesce(v_expired, 'not refused'), v_unknown, v_inactive, v_open_limit, v_ip_limit));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(17, 'a reset link works once for 30 minutes, kills the other links, and reveals nothing for unknown emails', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 18. password changes: your own only, staff resets keep the old rules, the app cannot go around them
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_sid int := pg_temp.id('signup_student');
  v_admin int := pg_temp.id('admin');
  v_lib int := pg_temp.id('librarian');
  v_own boolean; v_other text; v_lib_staff text; v_self text; v_must boolean; v_admin_ok boolean;
  v_app_store text := 'allowed'; v_app_read text := 'allowed'; v_app_login boolean; v_hash text;
BEGIN
  PERFORM pg_temp.act('student', v_sid);
  PERFORM fn_set_password('student', v_sid, pg_temp.fake_hash('own'), false);
  v_own := (SELECT password_hash = pg_temp.fake_hash('own') FROM student WHERE student_id = v_sid);
  PERFORM pg_temp.act('student', v_sid + 1000);
  BEGIN PERFORM fn_set_password('student', v_sid, pg_temp.fake_hash('other'), false);
  EXCEPTION WHEN SQLSTATE 'LM004' THEN v_other := SQLERRM; END;

  PERFORM pg_temp.act('staff', v_lib);
  PERFORM fn_staff_reset_password(v_lib, 'student', v_sid, pg_temp.fake_hash('temp'));
  v_must := (SELECT must_change_password FROM student WHERE student_id = v_sid);
  BEGIN PERFORM fn_staff_reset_password(v_lib, 'staff', v_admin, pg_temp.fake_hash('temp2'));
  EXCEPTION WHEN SQLSTATE 'LM004' THEN v_lib_staff := SQLERRM; END;
  PERFORM pg_temp.act('staff', v_admin);
  PERFORM fn_staff_reset_password(v_admin, 'staff', v_lib, pg_temp.fake_hash('temp3'));
  v_admin_ok := (SELECT must_change_password FROM staff WHERE staff_id = v_lib);
  BEGIN PERFORM fn_staff_reset_password(v_admin, 'staff', v_admin, pg_temp.fake_hash('temp4'));
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_self := SQLERRM; END;

  v_hash := pg_temp.fake_hash('x');
  SET LOCAL ROLE lms_app;
  BEGIN PERFORM fn_auth_store_hash('staff', v_admin, v_hash, false);
  EXCEPTION WHEN insufficient_privilege THEN v_app_store := 'blocked'; END;
  BEGIN PERFORM 1 FROM password_reset LIMIT 1;
  EXCEPTION WHEN insufficient_privilege THEN v_app_read := 'blocked'; END;
  v_app_login := (SELECT NOT locked FROM fn_login_lookup('nobody@test.example', '10.18.0.1', 'staff'));
  RESET ROLE;
  PERFORM pg_temp.record(18, 'only you change your own password; staff resets keep the old rules; the app cannot go around them',
    v_own AND v_other IS NOT NULL AND v_must AND v_lib_staff LIKE '%Only an admin%' AND v_admin_ok AND v_self LIKE '%use Profile%'
      AND v_app_store = 'blocked' AND v_app_read = 'blocked' AND v_app_login,
    format('own %s | other: %s | librarian reset student, must change %s | librarian reset admin: %s | admin reset librarian %s | admin self: %s | app store hash %s, read password_reset %s, runs sign-in %s',
           v_own, coalesce(v_other, 'not refused'), v_must, coalesce(v_lib_staff, 'not refused'), v_admin_ok,
           coalesce(v_self, 'not refused'), v_app_store, v_app_read, v_app_login));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(18, 'only you change your own password; staff resets keep the old rules; the app cannot go around them', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 19. the sign-in story is in audit_logs, without any hash or token
-- ---------------------------------------------------------------------------
DO $$
DECLARE v_actions text[]; v_leaks int; v_trigger_dupes int; v_login_actor boolean;
BEGIN
  SELECT array_agg(DISTINCT a.action ORDER BY a.action) INTO v_actions
    FROM audit_logs a, t_meta m
   WHERE a.audit_id > m.audit_from
     AND a.action IN ('login', 'logout', 'sign_up', 'password_changed', 'password_reset_by_staff', 'password_reset_requested', 'password_reset');
  SELECT count(*) INTO v_leaks
    FROM audit_logs a, t_meta m
   WHERE a.audit_id > m.audit_from
     AND (a.detail::text ~ '\$2[aby]\$|\$argon2' OR a.detail::text ~ '[0-9a-f]{64}' OR a.detail ? 'password_hash' OR a.detail ? 'token_hash');
  -- The password routines do not also leave a plain "update" row from the trigger
  -- (test 10 updates a hash directly on purpose, so only accounts the routines touched are counted).
  SELECT count(*) INTO v_trigger_dupes
    FROM audit_logs a, t_meta m
   WHERE a.audit_id > m.audit_from AND a.action = 'update' AND a.table_name IN ('student', 'teacher', 'staff')
     AND a.detail ? 'password_changed'
     AND EXISTS (SELECT 1 FROM audit_logs b
                  WHERE b.table_name = a.table_name AND b.record_id = a.record_id
                    AND b.action IN ('password_changed', 'password_reset', 'password_reset_by_staff'));
  v_login_actor := EXISTS (SELECT 1 FROM audit_logs a, t_meta m WHERE a.audit_id > m.audit_from AND a.action = 'login'
                             AND a.actor_type = 'student' AND a.actor_id = pg_temp.id('signup_student'));
  PERFORM pg_temp.record(19, 'login, logout, sign_up and password resets are audited, with no hash or token in any row',
    v_actions @> ARRAY['login', 'logout', 'password_changed', 'password_reset', 'password_reset_by_staff', 'password_reset_requested', 'sign_up']
      AND v_leaks = 0 AND v_trigger_dupes = 0 AND v_login_actor,
    format('actions %s | rows with a hash or token %s | duplicate trigger rows %s | login actor right %s', v_actions, v_leaks, v_trigger_dupes, v_login_actor));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(19, 'login, logout, sign_up and password resets are audited, with no hash or token in any row', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 20. Book: fn_create_book keeps the ISBN, limit and category rules; fn_list_books and fn_get_book read them back
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_id int; v_id2 int; v_isbn text; v_dupe text; v_bad_isbn text; v_limit text; v_cat1 text; v_cat2 text;
  v_found int; v_total bigint; v_by_isbn int; v_get record; v_upd_dupe text; v_title text; v_only int; v_cat3 text;
BEGIN
  PERFORM pg_temp.act('staff', v_lib);
  v_id := fn_create_book('0-306-40615-2', 'Tidy Test Book', 'Test Author', '  testing   shelf ', 2, 450, v_lib);
  SELECT isbn, category INTO v_isbn, v_cat1 FROM book WHERE book_id = v_id;
  BEGIN PERFORM fn_create_book('978-0-306-40615-7', 'Same ISBN', 'Test Author', 'Testing', 1, 1, v_lib);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_dupe := SQLERRM; END;
  BEGIN PERFORM fn_create_book('978-0-306-40615-8', 'Bad ISBN', 'Test Author', 'Testing', 1, 1, v_lib);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_bad_isbn := SQLERRM; END;
  BEGIN PERFORM fn_create_book(NULL, 'Six copies', 'Test Author', 'Testing', 6, 1, v_lib);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_limit := SQLERRM; END;
  v_id2 := fn_create_book(NULL, 'Tidy Test Book Two', 'Test Author', 'TESTING SHELF', 1, 0, v_lib);
  SELECT category INTO v_cat2 FROM book WHERE book_id = v_id2;
  SELECT count(*), max(total_count) INTO v_found, v_total FROM fn_list_books('tidy test', NULL, false, false, 1, 0);
  SELECT count(*) INTO v_by_isbn FROM fn_list_books('0306406157');
  SELECT * INTO v_get FROM fn_get_book(v_id);
  -- Edit: details only, and an ISBN that belongs to another book is refused.
  PERFORM fn_update_book_details(v_id2, NULL, 'Tidy Test Book Renamed', 'Test Author', 'Testing shelf', 10, v_lib);
  SELECT title INTO v_title FROM book WHERE book_id = v_id2;
  BEGIN PERFORM fn_update_book_details(v_id2, '9780306406157', 'X', 'Y', 'Z', 1, v_lib);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_upd_dupe := SQLERRM; END;
  -- Fixing only the letter case of a category no other book uses works.
  PERFORM fn_update_book_details(v_id2, NULL, 'Tidy Test Book Renamed', 'Test Author', 'Lone shelf', 10, v_lib);
  PERFORM fn_update_book_details(v_id2, NULL, 'Tidy Test Book Renamed', 'Test Author', 'Lone Shelf', 10, v_lib);
  SELECT category INTO v_cat3 FROM book WHERE book_id = v_id2;
  -- Only available: a title with every copy out is left out.
  UPDATE book SET copies_available = 0 WHERE book_id = v_id2;
  SELECT count(*) INTO v_only FROM fn_list_books('Tidy Test Book', NULL, true);
  PERFORM pg_temp.record(20, 'fn_create_book refuses a duplicate ISBN and more than 5 copies; fn_list_books and fn_get_book read titles back',
    v_isbn = '978-0306406157' AND v_dupe LIKE '%already exists: Tidy Test Book%' AND v_bad_isbn LIKE '%not a valid ISBN%'
      AND v_limit LIKE '%from 1 to 5%' AND v_cat1 = 'testing shelf' AND v_cat2 = 'testing shelf'
      AND v_found = 1 AND v_total = 2 AND v_by_isbn = 1 AND v_get.copy_limit = 5 AND v_get.copies_available = 2
      AND v_title = 'Tidy Test Book Renamed' AND v_upd_dupe LIKE '%already exists%' AND v_only = 1 AND v_cat3 = 'Lone Shelf',
    format('isbn %s | dupe: %s | bad: %s | limit: %s | categories %s / %s / %s | list %s of %s, by ISBN %s | get limit %s | renamed %s | update dupe: %s | only available %s',
           v_isbn, coalesce(v_dupe, 'not refused'), coalesce(v_bad_isbn, 'not refused'), coalesce(v_limit, 'not refused'),
           v_cat1, v_cat2, v_cat3, v_found, v_total, v_by_isbn, v_get.copy_limit, v_title, coalesce(v_upd_dupe, 'not refused'), v_only));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(20, 'fn_create_book refuses a duplicate ISBN and more than 5 copies; fn_list_books and fn_get_book read titles back', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 21. Fine: fn_create_fine needs a real loan, a known kind and an amount above zero; one overdue fine per loan
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_s int := pg_temp.new_student('t21');
  v_b int := pg_temp.new_book('t21', 2, 800);
  v_loan int; v_missing text; v_zero text; v_kind text; v_fine int; v_over1 int; v_over2 text;
  v_listed int; v_total bigint; v_get record; v_status text;
BEGIN
  PERFORM pg_temp.act('staff', v_lib);
  v_loan := pg_temp.issue(v_s, NULL, v_b, v_lib);
  BEGIN PERFORM fn_create_fine(999999, 'damaged', 100, v_lib);
  EXCEPTION WHEN SQLSTATE 'LM002' THEN v_missing := SQLERRM; END;
  BEGIN PERFORM fn_create_fine(v_loan, 'damaged', 0, v_lib);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_zero := SQLERRM; END;
  BEGIN PERFORM fn_create_fine(v_loan, 'late', 50, v_lib);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_kind := SQLERRM; END;
  v_fine := fn_create_fine(v_loan, 'damaged', 250.5, v_lib);
  PERFORM pg_temp.give_back(v_loan, v_lib, 'good');   -- an overdue fine can be added by hand only once the loan is back
  v_over1 := fn_create_fine(v_loan, 'overdue', 30, v_lib);
  BEGIN PERFORM fn_create_fine(v_loan, 'overdue', 30, v_lib);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_over2 := SQLERRM; END;
  SELECT count(*), max(total_count) INTO v_listed, v_total FROM fn_list_fines(NULL, NULL, v_s, NULL, 1, 0);
  SELECT * INTO v_get FROM fn_get_fine(v_fine);
  SELECT status INTO v_status FROM fine WHERE fine_id = v_fine;
  PERFORM pg_temp.record(21, 'fn_create_fine refuses a missing loan, a zero amount, an unknown kind and a 2nd overdue fine',
    v_missing IS NOT NULL AND v_zero LIKE '%more than%' AND v_kind LIKE '%overdue, lost or damaged%' AND v_status = 'unpaid'
      AND v_over1 IS NOT NULL AND v_over2 LIKE '%at most one%' AND v_listed = 1 AND v_total = 2
      AND v_get.amount = 250.50 AND v_get.borrower_type = 'student',
    format('missing: %s | zero: %s | kind: %s | status %s | 2nd overdue: %s | list %s of %s | get %s %s',
           coalesce(v_missing, 'not refused'), coalesce(v_zero, 'not refused'), coalesce(v_kind, 'not refused'), v_status,
           coalesce(v_over2, 'not refused'), v_listed, v_total, v_get.amount, v_get.borrower_type));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(21, 'fn_create_fine refuses a missing loan, a zero amount, an unknown kind and a 2nd overdue fine', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 22. People: only an admin creates staff; new accounts must change the temporary password; lists and gets work
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_admin int := pg_temp.id('admin');
  v_lib int := pg_temp.id('librarian');
  v_tag text := txid_current()::text;
  v_lib_try text; v_staff int; v_stu int; v_tea int; v_dupe text; v_plain text; v_must boolean[]; v_list int; v_total bigint;
  v_get_staff record; v_get_stu record; v_get_tea record; v_upd text; v_courses int;
BEGIN
  PERFORM pg_temp.act('staff', v_lib);
  BEGIN PERFORM fn_create_staff('Lib', NULL, 'Try', 'libtry.' || v_tag || '@test.example', pg_temp.fake_hash('s1'), 'admin', NULL, v_lib);
  EXCEPTION WHEN SQLSTATE 'LM004' THEN v_lib_try := SQLERRM; END;
  v_stu := fn_create_student('Crud', NULL, 'Student', 'BS Information Technology', 2, '0917 555 0001',
                             'crud.student.' || v_tag || '@test.example', pg_temp.fake_hash('s2'), v_lib);
  v_tea := fn_create_teacher('Crud', NULL, 'Teacher', 'Mathematics', NULL, 'crud.teacher.' || v_tag || '@test.example',
                             pg_temp.fake_hash('s3'), v_lib);
  BEGIN PERFORM fn_create_student('Dup', NULL, 'Student', 'BSIT', 1, NULL, 'CRUD.STUDENT.' || v_tag || '@test.example', pg_temp.fake_hash('s4'), v_lib);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_dupe := SQLERRM; END;
  BEGIN PERFORM fn_create_teacher('Plain', NULL, 'Text', 'English', NULL, 'plain.' || v_tag || '@test.example', 'not-a-hash', v_lib);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_plain := SQLERRM; END;
  PERFORM pg_temp.act('staff', v_admin);
  v_staff := fn_create_staff('Crud', NULL, 'Staff', 'crud.staff.' || v_tag || '@test.example', pg_temp.fake_hash('s5'), 'librarian', NULL, v_admin, current_date);
  PERFORM fn_update_staff(v_staff, 'Crud', 'M', 'Staffer', 'crud.staff.' || v_tag || '@test.example', 'librarian', '0917 555 0002', current_date, v_admin);
  BEGIN PERFORM fn_update_staff(v_staff, 'Crud', NULL, 'Staffer', 'x', 'librarian', NULL, NULL, v_admin);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_upd := SQLERRM; END;
  v_must := ARRAY[(SELECT must_change_password FROM staff WHERE staff_id = v_staff),
                  (SELECT must_change_password FROM student WHERE student_id = v_stu),
                  (SELECT must_change_password FROM teacher WHERE teacher_id = v_tea)];
  SELECT count(*), max(total_count) INTO v_list, v_total FROM fn_list_students('crud student', true, 5, 0);
  SELECT * INTO v_get_staff FROM fn_get_staff(v_staff);
  SELECT * INTO v_get_stu FROM fn_get_student(v_stu);
  SELECT * INTO v_get_tea FROM fn_get_teacher(v_tea);
  SELECT count(*) INTO v_courses FROM fn_list_courses() c WHERE c.course = 'BS Information Technology';
  PERFORM pg_temp.record(22, 'only an admin creates staff; new people must change their password; duplicates and non-hashes are refused',
    v_lib_try LIKE '%Only an admin%' AND v_dupe LIKE '%already uses this email%' AND v_plain LIKE '%password_hash()%'
      AND v_must = ARRAY[true, true, true] AND v_list = 1 AND v_total = 1 AND v_get_staff.last_name = 'Staffer'
      AND v_get_staff.position = 'librarian' AND v_get_stu.year_level = 2 AND v_get_tea.department = 'Mathematics'
      AND v_upd LIKE '%full email address%' AND v_courses = 1,
    format('librarian makes staff: %s | dup: %s | plain: %s | must change %s | list %s of %s | staff %s %s | student year %s | teacher %s | bad email: %s',
           coalesce(v_lib_try, 'not refused'), coalesce(v_dupe, 'not refused'), coalesce(v_plain, 'not refused'), v_must,
           v_list, v_total, v_get_staff.last_name, v_get_staff.position, v_get_stu.year_level, v_get_tea.department, coalesce(v_upd, 'not refused')));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(22, 'only an admin creates staff; new people must change their password; duplicates and non-hashes are refused', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 23. lms_app cannot read or write password_hash, and cannot insert or update people or books directly
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_sel text := 'allowed'; v_names boolean; v_upd text := 'allowed'; v_ins_person text := 'allowed'; v_ins_book text := 'allowed';
  v_upd_book text := 'allowed'; v_fn_ok boolean; v_leaky text;
BEGIN
  -- No function but fn_login_lookup ever returns a password hash.
  SELECT string_agg(p.proname, ', ') INTO v_leaky
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = 'lms' AND pg_get_function_result(p.oid) ILIKE '%password_hash%' AND p.proname <> 'fn_login_lookup';
  SET LOCAL ROLE lms_app;
  BEGIN PERFORM password_hash FROM staff LIMIT 1;
  EXCEPTION WHEN insufficient_privilege THEN v_sel := 'blocked'; END;
  v_names := (SELECT count(*) > 0 FROM (SELECT first_name, email FROM student LIMIT 1) x);
  BEGIN UPDATE student SET password_hash = 'x' WHERE false;
  EXCEPTION WHEN insufficient_privilege THEN v_upd := 'blocked'; END;
  BEGIN INSERT INTO teacher (first_name, last_name, department, email, password_hash) VALUES ('A', 'B', 'C', 'd@e.fg', 'x');
  EXCEPTION WHEN insufficient_privilege THEN v_ins_person := 'blocked'; END;
  BEGIN INSERT INTO book (title, author, category, copies_total, copies_available, replacement_cost, added_by_id) VALUES ('A', 'B', 'C', 1, 1, 1, 1);
  EXCEPTION WHEN insufficient_privilege THEN v_ins_book := 'blocked'; END;
  BEGIN UPDATE book SET title = title WHERE false;
  EXCEPTION WHEN insufficient_privilege THEN v_upd_book := 'blocked'; END;
  v_fn_ok := (SELECT count(*) >= 1 FROM fn_list_books(NULL, NULL, false, true, 1, 0));
  RESET ROLE;
  PERFORM pg_temp.record(23, 'lms_app cannot SELECT or write password_hash, nor insert or update people and books directly',
    v_sel = 'blocked' AND v_names AND v_upd = 'blocked' AND v_ins_person = 'blocked' AND v_ins_book = 'blocked'
      AND v_upd_book = 'blocked' AND v_fn_ok AND v_leaky IS NULL,
    format('select hash %s | other columns readable %s | update hash %s | insert person %s | insert book %s | update book %s | functions work %s | functions returning a hash: %s',
           v_sel, v_names, v_upd, v_ins_person, v_ins_book, v_upd_book, v_fn_ok, coalesce(v_leaky, 'none')));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(23, 'lms_app cannot SELECT or write password_hash, nor insert or update people and books directly', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 24. Transaction: view_transactions filters by status, person and date; fn_get_transaction; your own profile only
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_s int := pg_temp.new_student('t24');
  v_b1 int := pg_temp.new_book('t24a', 1, 100);
  v_b2 int := pg_temp.new_book('t24b', 1, 100);
  v_l1 int; v_l2 int; v_active int; v_past int; v_other int; v_dated int; v_get record; v_total bigint; v_profile text; v_name text;
BEGIN
  PERFORM pg_temp.act('staff', v_lib);
  v_l1 := pg_temp.issue(v_s, NULL, v_b1, v_lib);
  v_l2 := pg_temp.issue(v_s, NULL, v_b2, v_lib);
  PERFORM pg_temp.give_back(v_l2, v_lib, 'good');
  SELECT count(*), max(total_count) INTO v_active, v_total FROM view_transactions('active', NULL, NULL, NULL, v_s, NULL);
  SELECT count(*) INTO v_past FROM view_transactions('past', NULL, NULL, NULL, v_s, NULL);
  SELECT count(*) INTO v_other FROM view_transactions(NULL, NULL, NULL, NULL, v_s + 100000, NULL);
  SELECT count(*) INTO v_dated FROM view_transactions('all', 'Test book t24', current_date + 1, NULL, NULL, NULL);
  SELECT * INTO v_get FROM fn_get_transaction(v_l1);
  -- fn_update_my_profile: you, and only you.
  PERFORM pg_temp.act('student', v_s);
  PERFORM fn_update_my_profile('student', v_s, 'Renamed', NULL, 'Student', '0917 555 0003', NULL);
  SELECT first_name INTO v_name FROM student WHERE student_id = v_s;
  PERFORM pg_temp.act('student', v_s + 1);
  BEGIN PERFORM fn_update_my_profile('student', v_s, 'Hacker', NULL, 'Student', NULL, NULL);
  EXCEPTION WHEN SQLSTATE 'LM004' THEN v_profile := SQLERRM; END;
  PERFORM pg_temp.record(24, 'view_transactions filters by status, person and date; fn_get_transaction; profiles change only your own',
    v_active = 1 AND v_total = 1 AND v_past = 1 AND v_other = 0 AND v_dated = 0 AND v_get.book_id = v_b1
      AND v_get.display_status = 'borrowed' AND v_name = 'Renamed' AND v_profile IS NOT NULL,
    format('active %s (total %s), past %s, someone else %s, borrowed after tomorrow %s | get book %s %s | renamed %s | other person: %s',
           v_active, v_total, v_past, v_other, v_dated, v_get.book_id, v_get.display_status, v_name, coalesce(v_profile, 'not refused')));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(24, 'view_transactions filters by status, person and date; fn_get_transaction; profiles change only your own', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 25. a title with every copy out can be requested (it waits) but not approved; a title with no copies left cannot
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_a int := pg_temp.new_student('t25a');
  v_b int := pg_temp.new_student('t25b');
  v_c int := pg_temp.new_student('t25c');
  v_book int := pg_temp.new_book('t25', 1, 500);
  v_loan int; v_wait int; v_approve text; v_gone text;
BEGIN
  PERFORM pg_temp.act('staff', v_lib);
  v_loan := pg_temp.issue(v_a, NULL, v_book, v_lib);           -- the only copy goes out
  PERFORM pg_temp.act('student', v_b);
  v_wait := fn_create_request(v_b, NULL, v_book);                       -- allowed: it waits
  PERFORM pg_temp.act('staff', v_lib);
  BEGIN PERFORM fn_approve_request(v_wait, v_lib, current_date + 1, '09:00', 'Ready', 'Ready for pickup.');
  EXCEPTION WHEN SQLSTATE 'LM003' THEN v_approve := SQLERRM; END;
  PERFORM pg_temp.give_back(v_loan, v_lib, 'lost', NULL);                  -- the copy is lost: none left at all
  PERFORM pg_temp.act('student', v_c);
  BEGIN PERFORM fn_create_request(v_c, NULL, v_book);
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_gone := SQLERRM; END;
  PERFORM pg_temp.record(25, 'a title with every copy out can be requested but not approved; a title with no copies left cannot be requested',
    v_wait IS NOT NULL AND v_approve LIKE '%No copy of%' AND v_gone LIKE '%no copies left in the library%',
    format('waiting request %s | approve: %s | no copies left: %s', v_wait, coalesce(v_approve, 'not refused'), coalesce(v_gone, 'not refused')));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(25, 'a title with every copy out can be requested but not approved; a title with no copies left cannot be requested', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 26. sessions in the database (SESSION_DRIVER=db): only through fn_session_*
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_id text := 'smoke' || md5(random()::text);
  v_empty text; v_read text; v_again text; v_gone text; v_bad text; v_gc int; v_table text := 'allowed'; v_app_rw boolean;
BEGIN
  v_empty := fn_session_read(v_id);
  PERFORM fn_session_write(v_id, 'csrf|s:4:"abcd";');
  PERFORM fn_session_write(v_id, 'csrf|s:4:"wxyz";');                      -- a second write replaces the first
  v_read := fn_session_read(v_id);
  UPDATE app_session SET updated_at = now() - interval '3 hours' WHERE id = v_id;
  v_gc := fn_session_gc(3600);
  v_again := fn_session_read(v_id);
  PERFORM fn_session_write(v_id || 'b', 'x');
  PERFORM fn_session_destroy(v_id || 'b');
  v_gone := fn_session_read(v_id || 'b');
  BEGIN PERFORM fn_session_write('bad id!', 'x');
  EXCEPTION WHEN SQLSTATE 'LM001' THEN v_bad := SQLERRM; END;
  SET LOCAL ROLE lms_app;
  BEGIN PERFORM 1 FROM app_session LIMIT 1;
  EXCEPTION WHEN insufficient_privilege THEN v_table := 'blocked'; END;
  PERFORM fn_session_write(v_id || 'c', 'y');
  v_app_rw := fn_session_read(v_id || 'c') = 'y';
  PERFORM fn_session_destroy(v_id || 'c');
  RESET ROLE;
  PERFORM pg_temp.record(26, 'sessions are stored, replaced, expired and destroyed only through the fn_session_* routines',
    v_empty IS NULL AND v_read = 'csrf|s:4:"wxyz";' AND v_gc >= 1 AND v_again IS NULL AND v_gone IS NULL AND v_bad IS NOT NULL
      AND v_table = 'blocked' AND v_app_rw,
    format('new id reads %s | read %s | gc removed %s, then %s | destroyed %s | bad id: %s | app reads table %s, uses routines %s',
           coalesce(v_empty, 'nothing'), v_read, v_gc, coalesce(v_again, 'nothing'), coalesce(v_gone, 'nothing'),
           coalesce(v_bad, 'not refused'), v_table, v_app_rw));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(26, 'sessions are stored, replaced, expired and destroyed only through the fn_session_* routines', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 27. Active / Inactive in Manage Users follows signing in and out (and goes inactive when idle)
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_s int := pg_temp.new_student('t27');
  v_email text := (SELECT email FROM student WHERE student_id = v_s);
  v_lib int := pg_temp.id('librarian');
  v_never boolean; v_in boolean; v_out boolean; v_back boolean; v_idle boolean; v_touch_idle boolean; v_lib_in boolean;
  v_listed boolean; v_app text := 'allowed'; v_seen timestamptz;
BEGIN
  SELECT is_signed_in INTO v_never FROM v_user_directory WHERE user_type = 'student' AND user_id = v_s;   -- never used
  PERFORM fn_record_login(v_email, '10.27.0.1', 'member', true, 'student', v_s);
  SELECT is_signed_in INTO v_in FROM v_user_directory WHERE user_type = 'student' AND user_id = v_s;
  PERFORM fn_logout('student', v_s);
  SELECT is_signed_in INTO v_out FROM v_user_directory WHERE user_type = 'student' AND user_id = v_s;
  -- The heartbeat refreshes a signed-in person only; it never signs anyone in.
  PERFORM fn_presence_touch('student', v_s);
  SELECT is_signed_in INTO v_touch_idle FROM v_user_directory WHERE user_type = 'student' AND user_id = v_s;
  PERFORM fn_record_login(v_email, '10.27.0.1', 'member', true, 'student', v_s);
  SELECT is_signed_in INTO v_back FROM v_user_directory WHERE user_type = 'student' AND user_id = v_s;
  -- Closing the browser without signing out: after the idle time the person counts as signed out.
  UPDATE account_presence SET last_seen = now() - make_interval(mins => fn_setting_int('session_idle_minutes', 30) + 1)
   WHERE user_type = 'student' AND user_id = v_s;
  SELECT is_signed_in INTO v_idle FROM v_user_directory WHERE user_type = 'student' AND user_id = v_s;
  PERFORM fn_presence_touch('student', v_s);                                -- still signed in in the table, so it refreshes
  SELECT is_signed_in, last_seen INTO v_lib_in, v_seen FROM v_user_directory WHERE user_type = 'student' AND user_id = v_s;
  -- The list the page reads carries the column, and staff are tracked the same way.
  PERFORM fn_record_login((SELECT email FROM staff WHERE staff_id = v_lib), '10.27.0.2', 'staff', true, 'staff', v_lib);
  v_listed := (SELECT bool_or(l.is_signed_in) FROM fn_list_staff(NULL, NULL, 50, 0) l WHERE l.user_id = v_lib);
  SET LOCAL ROLE lms_app;
  BEGIN INSERT INTO account_presence VALUES ('student', v_s + 1000, true, now());
  EXCEPTION WHEN insufficient_privilege THEN v_app := 'blocked'; END;
  RESET ROLE;
  PERFORM pg_temp.record(27, 'Active / Inactive follows signing in and out, and goes inactive when idle',
    v_never = false AND v_in AND NOT v_out AND NOT v_touch_idle AND v_back AND NOT v_idle AND v_lib_in AND v_seen > now() - interval '1 minute'
      AND v_listed AND v_app = 'blocked',
    format('never signed in %s | after sign-in %s | after sign-out %s | heartbeat while signed out %s | signed in again %s | idle past the limit %s | heartbeat refreshes %s | staff list shows it %s | app writes the table: %s',
           v_never, v_in, v_out, v_touch_idle, v_back, v_idle, v_lib_in, v_listed, v_app));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(27, 'Active / Inactive follows signing in and out, and goes inactive when idle', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 28. pgcrypto: passwords hashed and checked inside the database (04d_security.sql)
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_email text := 'crypt.' || txid_current() || '@test.example';
  v_pw    text := 'Tr0ub4dor&3-pgcrypto';
  r record;
  v_reg text; v_hash text; v_hash_ok boolean; v_plain_in_row boolean;
  v_dup text; v_short text; v_staff text; v_junk text;
  v_good text; v_bad text; v_unknown text; v_kind text; v_kind_code text; v_null text; v_php text;
  v_php_id int; v_php_email text := 'crypt.php.' || txid_current() || '@test.example';
  v_lock text; v_inactive text; v_app text := 'allowed'; v_n int;
BEGIN
  SELECT status, user_id INTO r FROM register_user('student', 'Crypt', NULL, 'Tester', v_email, v_pw, 'BSIT', 2, NULL, NULL, '10.28.0.1');
  v_reg := r.status;
  SELECT password_hash INTO v_hash FROM student WHERE student_id = r.user_id;
  v_hash_ok := left(v_hash, 7) = '$2a$12$' AND fn_auth_hash_ok(v_hash);
  v_plain_in_row := v_hash LIKE '%' || v_pw || '%';

  -- Refusals come back as a status row, never as an error (an error would put the password in the server log).
  SELECT status INTO v_dup   FROM register_user('student', 'Crypt', NULL, 'Again', upper(v_email), v_pw, 'BSIT', 2, NULL, NULL, NULL);
  SELECT status INTO v_short FROM register_user('student', 'Crypt', NULL, 'Short', 'short.' || v_email, 'abc', 'BSIT', 2, NULL, NULL, NULL);
  SELECT status INTO v_staff FROM register_user('staff', 'Crypt', NULL, 'Staff', 'staff.' || v_email, v_pw, NULL, NULL, 'IT', NULL, NULL);
  SELECT status INTO v_junk  FROM register_user('student', 'Crypt', NULL, 'Year', 'year.' || v_email, v_pw, 'BSIT', 9, NULL, NULL, NULL);

  SELECT status INTO v_good    FROM authenticate_user(v_email, '10.28.0.2', 'member', v_pw);
  SELECT status INTO v_bad     FROM authenticate_user(v_email, '10.28.0.2', 'member', v_pw || 'x');
  SELECT status INTO v_unknown FROM authenticate_user('nobody.' || v_email, '10.28.0.3', 'member', v_pw);
  SELECT status, error_code INTO v_kind, v_kind_code FROM authenticate_user(v_email, '10.28.0.2', 'banana', v_pw);
  SELECT status INTO v_null    FROM authenticate_user(NULL, NULL, NULL, NULL);

  -- A hash made by PHP ($2y$) is read too: same bcrypt, different prefix.
  INSERT INTO student (first_name, last_name, course, year_level, email, password_hash)
  VALUES ('Crypt', 'Php', 'BSIT', 1, v_php_email, '$2y$' || substr(extensions.crypt(v_pw, extensions.gen_salt('bf', 4)), 5))
  RETURNING student_id INTO v_php_id;
  SELECT status INTO v_php FROM authenticate_user(v_php_email, '10.28.0.4', 'member', v_pw);

  -- Five wrong passwords lock the email, even for the right password. The refused 6th try is not recorded: a try made
  -- while locked must not extend the lock, so there are 5 failure rows, not 6 (checks 44 and 45).
  FOR i IN 1..5 LOOP PERFORM 1 FROM authenticate_user(v_php_email, '10.28.0.5', 'member', 'wrong-' || i); END LOOP;
  SELECT status INTO v_lock FROM authenticate_user(v_php_email, '10.28.0.5', 'member', v_pw);
  SELECT count(*) INTO v_n FROM login_attempt WHERE email = v_php_email AND NOT success;

  UPDATE student SET is_active = false WHERE email = v_email;
  SELECT status INTO v_inactive FROM authenticate_user(v_email, '10.28.0.6', 'member', v_pw);

  -- The hashing helper is internal: the site's role cannot run it.
  SET LOCAL ROLE lms_app;
  BEGIN PERFORM fn_pw_hash('x'); EXCEPTION WHEN insufficient_privilege THEN v_app := 'blocked'; END;
  RESET ROLE;

  PERFORM pg_temp.record(28, 'pgcrypto: register_user and authenticate_user hash and check passwords in the database, and never raise',
    v_reg = 'ok' AND v_hash_ok AND NOT v_plain_in_row
      AND v_dup = 'rule' AND v_short = 'rule' AND v_staff = 'rule' AND v_junk = 'rule'
      AND v_good = 'ok' AND v_bad = 'wrong' AND v_unknown = 'wrong' AND v_kind = 'error' AND v_kind_code = 'LM001' AND v_null = 'error'
      AND v_php = 'ok' AND v_lock = 'locked' AND v_n = 5 AND v_inactive = 'inactive' AND v_app = 'blocked',
    format('sign-up %s | hash $2a$12$ and accepted %s | plaintext in the hash %s | duplicate %s | short password %s | staff %s | bad year %s | '
           'right password %s | wrong %s | unknown email %s | bad kind %s | NULLs %s | PHP $2y$ hash %s | 6th try %s (%s failures) | inactive %s | lms_app and fn_pw_hash %s',
           v_reg, v_hash_ok, v_plain_in_row, v_dup, v_short, v_staff, v_junk, v_good, v_bad, v_unknown, v_kind, v_null, v_php, v_lock, v_n, v_inactive, v_app));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(28, 'pgcrypto: register_user and authenticate_user hash and check passwords in the database, and never raise', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 29. One-time codes: hashed, 10 minutes, 5 tries, one at a time, 5 an hour, never raising (04d_security.sql)
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_s int := pg_temp.new_student('t29');
  v_s2 int := pg_temp.new_student('t29b');
  g record; v_code1 text; v_code2 text; v_code3 text;
  v_ok1 text; v_old text; v_again text; v_space text; v_wrong text; v_left int; v_locked text; v_after_lock text;
  v_expired text; v_limit text; v_none text; v_inactive text; v_type text; v_null text;
  v_hash text; v_hash_ok boolean; v_open int; v_leak boolean; v_app text := 'allowed';
BEGIN
  SELECT * INTO g FROM generate_otp('student', v_s, '10.29.0.1');
  v_code1 := g.code;
  SELECT code_hash INTO v_hash FROM user_otps WHERE student_id = v_s;
  v_hash_ok := g.status = 'ok' AND v_code1 ~ '^[0-9]{6}$' AND left(v_hash, 7) = '$2a$10$' AND v_hash NOT LIKE '%' || v_code1 || '%'
               AND g.to_email IS NOT NULL AND g.valid_until BETWEEN now() + interval '9 minutes' AND now() + interval '11 minutes';

  -- A newer code cancels the older one.
  SELECT code INTO v_code2 FROM generate_otp('student', v_s, '10.29.0.1');
  SELECT status INTO v_old FROM verify_otp('student', v_s, v_code1, '10.29.0.1');
  SELECT count(*) INTO v_open FROM user_otps WHERE student_id = v_s AND used_at IS NULL;

  -- Wrong tries count down (the old code typed above was the first try on the new one), and the fifth cancels the
  -- code, even for the right code afterwards.
  SELECT status, tries_left INTO v_wrong, v_left FROM verify_otp('student', v_s, 'abcdef', '10.29.0.1');
  PERFORM verify_otp('student', v_s, '1', NULL);
  PERFORM verify_otp('student', v_s, '2', NULL);
  SELECT status INTO v_locked FROM verify_otp('student', v_s, 'wrong-5', NULL);
  SELECT status INTO v_after_lock FROM verify_otp('student', v_s, v_code2, NULL);

  -- A fresh code works once, with spaces ignored.
  SELECT code INTO v_code3 FROM generate_otp('student', v_s, NULL);
  SELECT status INTO v_space FROM verify_otp('student', v_s, ' ' || substr(v_code3, 1, 3) || ' ' || substr(v_code3, 4) || ' ', NULL);
  SELECT status INTO v_again FROM verify_otp('student', v_s, v_code3, NULL);

  -- Ten minutes: a code past its time is expired.
  PERFORM 1 FROM generate_otp('student', v_s2, NULL);
  UPDATE user_otps SET created_at = now() - interval '20 minutes', expires_at = now() - interval '10 minutes' WHERE student_id = v_s2;
  SELECT status INTO v_expired FROM verify_otp('student', v_s2, '000000', NULL);

  -- At most 5 codes an hour per account.
  FOR i IN 1..4 LOOP PERFORM 1 FROM generate_otp('student', v_s2, NULL); END LOOP;
  SELECT status INTO v_limit FROM generate_otp('student', v_s2, NULL);

  -- No account, no code; nothing raises.
  SELECT status INTO v_none FROM generate_otp('student', 999999, NULL);
  UPDATE student SET is_active = false WHERE student_id = v_s2;
  SELECT status INTO v_inactive FROM generate_otp('student', v_s2, NULL);
  SELECT status INTO v_type FROM generate_otp('banana', 1, NULL);
  SELECT status INTO v_null FROM verify_otp(NULL, NULL, NULL, NULL);

  SELECT bool_or(detail::text ~ '\$2|[0-9a-f]{20}' OR detail::text LIKE '%' || v_code1 || '%' OR detail::text LIKE '%' || v_code3 || '%')
    INTO v_leak FROM audit_logs WHERE action LIKE 'otp\_%' AND actor_id IN (v_s, v_s2);

  SET LOCAL ROLE lms_app;
  BEGIN PERFORM count(*) FROM user_otps; EXCEPTION WHEN insufficient_privilege THEN v_app := 'blocked'; END;
  RESET ROLE;

  PERFORM pg_temp.record(29, 'one-time codes: hashed, one at a time, 5 tries, 10 minutes, 5 an hour; nothing raises and no code is audited',
    v_hash_ok AND v_old = 'wrong' AND v_open = 1
      AND v_wrong = 'wrong' AND v_left = 3 AND v_locked = 'locked' AND v_after_lock = 'expired'
      AND v_space = 'ok' AND v_again = 'expired' AND v_expired = 'expired' AND v_limit = 'limit'
      AND v_none = 'none' AND v_inactive = 'none' AND v_type = 'none' AND v_null IN ('expired', 'error')
      AND NOT coalesce(v_leak, false) AND v_app = 'blocked',
    format('code made, 6 digits, bcrypt hash, ~10 min %s | older code after a new one %s (open codes %s) | wrong try %s, %s left | 5th wrong %s | right code after that %s | '
           'right code with spaces %s | same code again %s | past 10 minutes %s | 6th code in an hour %s | unknown account %s | inactive %s | bad type %s | NULLs %s | code in audit %s | lms_app and user_otps %s',
           v_hash_ok, v_old, v_open, v_wrong, v_left, v_locked, v_after_lock, v_space, v_again, v_expired, v_limit, v_none, v_inactive, v_type, v_null, v_leak, v_app));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(29, 'one-time codes: hashed, one at a time, 5 tries, 10 minutes, 5 an hour; nothing raises and no code is audited', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- RLS checks 30-33 (04d_security.sql, section 3).
-- tests.sql runs as a superuser and a superuser skips row level security, so every check here switches to the
-- site's own roles (SET LOCAL ROLE lms_app / lms_owner / lms_report) and sets the actor, like PHP does. Each check
-- builds its data inside a block that is rolled back at the end, so the switches and settings are never left changed.
-- ---------------------------------------------------------------------------

-- What one role sees of the test people's requests, loans, fines and messages, as "requests/loans/fines/messages".
-- p_views reads the views the pages use instead of the tables.
CREATE FUNCTION pg_temp.seen(p_role text, p_type text, p_id int, p_a int, p_b int, p_t int, p_tx int[], p_views boolean)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE r int; l int; f int; m int;
BEGIN
  EXECUTE format('SET LOCAL ROLE %I', p_role);
  PERFORM set_config('app.actor_type', coalesce(p_type, ''), true), set_config('app.actor_id', coalesce(p_id::text, ''), true);
  IF p_views THEN
    SELECT count(*) INTO r FROM lms.v_request_detail x WHERE x.student_id IN (p_a, p_b) OR x.teacher_id = p_t;
    SELECT count(*) INTO l FROM lms.v_loan_detail x WHERE x.transaction_id = ANY (p_tx);
    SELECT count(*) INTO f FROM lms.v_fine_detail x WHERE x.transaction_id = ANY (p_tx);
    SELECT count(*) INTO m FROM lms.v_inbox x WHERE x.recipient_student_id IN (p_a, p_b) OR x.recipient_teacher_id = p_t;
  ELSE
    SELECT count(*) INTO r FROM lms.book_request x WHERE x.student_id IN (p_a, p_b) OR x.teacher_id = p_t;
    SELECT count(*) INTO l FROM lms."transaction" x WHERE x.transaction_id = ANY (p_tx);
    SELECT count(*) INTO f FROM lms.fine x WHERE x.transaction_id = ANY (p_tx);
    SELECT count(*) INTO m FROM lms.message x WHERE x.recipient_student_id IN (p_a, p_b) OR x.recipient_teacher_id = p_t;
  END IF;
  RESET ROLE;
  PERFORM set_config('app.actor_type', '', true), set_config('app.actor_id', '', true);
  RETURN format('%s/%s/%s/%s', r, l, f, m);
END $$;

-- Two students and a teacher, each with a request, a loan, a fine on that loan and a message. Returns their ids in t_ctx.
CREATE FUNCTION pg_temp.rls_people(p_key text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_a int := pg_temp.new_student(p_key || 'a');
  v_b int := pg_temp.new_student(p_key || 'b');
  v_t int; v_tx int;
BEGIN
  INSERT INTO teacher (first_name, last_name, department, email, password_hash)
  VALUES ('Test', upper(p_key) || 'T', 'Testing', p_key || 't.' || txid_current() || '@test.example', '!') RETURNING teacher_id INTO v_t;
  INSERT INTO t_ctx VALUES (p_key || 't', v_t) ON CONFLICT (key) DO UPDATE SET id = excluded.id;
  PERFORM fn_create_request(v_a, NULL, pg_temp.new_book(p_key || 'ra', 5, 100));
  PERFORM fn_create_request(v_b, NULL, pg_temp.new_book(p_key || 'rb', 5, 100));
  PERFORM fn_create_request(NULL, v_t, pg_temp.new_book(p_key || 'rt', 5, 100));
  v_tx := pg_temp.issue(v_a, NULL, pg_temp.new_book(p_key || 'la', 5, 100), v_lib);
  INSERT INTO t_ctx VALUES (p_key || 'xa', v_tx) ON CONFLICT (key) DO UPDATE SET id = excluded.id;
  PERFORM fn_create_fine(v_tx, 'damaged', 50, v_lib);
  v_tx := pg_temp.issue(v_b, NULL, pg_temp.new_book(p_key || 'lb', 5, 100), v_lib);
  INSERT INTO t_ctx VALUES (p_key || 'xb', v_tx) ON CONFLICT (key) DO UPDATE SET id = excluded.id;
  PERFORM fn_create_fine(v_tx, 'damaged', 50, v_lib);
  v_tx := pg_temp.issue(NULL, v_t, pg_temp.new_book(p_key || 'lt', 5, 100), v_lib);
  INSERT INTO t_ctx VALUES (p_key || 'xt', v_tx) ON CONFLICT (key) DO UPDATE SET id = excluded.id;
  PERFORM fn_create_fine(v_tx, 'damaged', 50, v_lib);
  PERFORM fn_send_message(v_lib, v_a, NULL, 'general', 'Hello A', 'Body');
  PERFORM fn_send_message(v_lib, v_b, NULL, 'general', 'Hello B', 'Body');
  PERFORM fn_send_message(v_lib, NULL, v_t, 'general', 'Hello T', 'Body');
END $$;

-- ---------------------------------------------------------------------------
-- 30. row level security is built in but switched off: nothing changes for anyone
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_forced int; v_off int; v_all text; v_a text; v_none text; v_owner text; v_report text;
  v_a_id int; v_b_id int; v_t_id int; v_tx int[];
BEGIN
  SELECT count(*) INTO v_forced FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = 'lms' AND c.relname IN ('book_request', 'transaction', 'fine', 'message') AND c.relrowsecurity AND c.relforcerowsecurity;
  SELECT count(*) INTO v_off FROM security_switch WHERE NOT is_on;
  BEGIN
    PERFORM pg_temp.rls_people('t30');
    v_a_id := pg_temp.id('t30a'); v_b_id := pg_temp.id('t30b'); v_t_id := pg_temp.id('t30t');
    v_tx := ARRAY[pg_temp.id('t30xa'), pg_temp.id('t30xb'), pg_temp.id('t30xt')];
    v_all    := pg_temp.seen('postgres', 'staff', pg_temp.id('librarian'), v_a_id, v_b_id, v_t_id, v_tx, false);
    v_a      := pg_temp.seen('lms_app', 'student', v_a_id, v_a_id, v_b_id, v_t_id, v_tx, false);
    v_none   := pg_temp.seen('lms_app', NULL, NULL, v_a_id, v_b_id, v_t_id, v_tx, true);
    v_owner  := pg_temp.seen('lms_owner', NULL, NULL, v_a_id, v_b_id, v_t_id, v_tx, false);
    v_report := pg_temp.seen('lms_report', NULL, NULL, v_a_id, v_b_id, v_t_id, v_tx, true);
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(30, 'row level security is built in (4 tables, forced) but switched off: every role sees everything, as before',
    v_forced = 4 AND v_off = 2 AND v_all = '3/3/3/3' AND v_a = '3/3/3/3' AND v_none = '3/3/3/3' AND v_owner = '3/3/3/3' AND v_report = '3/3/3/3',
    format('tables with RLS enabled and forced %s of 4 | switches off %s of 2 | as the superuser %s | student A %s | nobody known, via the views %s | the owner %s | report role %s',
           v_forced, v_off, v_all, v_a, v_none, v_owner, v_report));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(30, 'row level security is built in (4 tables, forced) but switched off: every role sees everything, as before', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 31. row level security on: a member sees only their own rows; staff and the system see all; nobody known sees none
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_a text; v_b text; v_t text; v_staff text; v_system text; v_none text; v_owner text; v_report text;
  v_va text; v_vt text; v_vnone text;
  v_a_id int; v_b_id int; v_t_id int; v_tx int[];
BEGIN
  BEGIN
    PERFORM pg_temp.rls_people('t31');
    v_a_id := pg_temp.id('t31a'); v_b_id := pg_temp.id('t31b'); v_t_id := pg_temp.id('t31t');
    v_tx := ARRAY[pg_temp.id('t31xa'), pg_temp.id('t31xb'), pg_temp.id('t31xt')];
    UPDATE security_switch SET is_on = true WHERE switch_name = 'rls';
    v_a      := pg_temp.seen('lms_app', 'student', v_a_id, v_a_id, v_b_id, v_t_id, v_tx, false);
    v_b      := pg_temp.seen('lms_app', 'student', v_b_id, v_a_id, v_b_id, v_t_id, v_tx, false);
    v_t      := pg_temp.seen('lms_app', 'teacher', v_t_id, v_a_id, v_b_id, v_t_id, v_tx, false);
    v_va     := pg_temp.seen('lms_app', 'student', v_a_id, v_a_id, v_b_id, v_t_id, v_tx, true);
    v_vt     := pg_temp.seen('lms_app', 'teacher', v_t_id, v_a_id, v_b_id, v_t_id, v_tx, true);
    v_staff  := pg_temp.seen('lms_app', 'staff', pg_temp.id('librarian'), v_a_id, v_b_id, v_t_id, v_tx, false);
    v_system := pg_temp.seen('lms_app', 'system', NULL, v_a_id, v_b_id, v_t_id, v_tx, false);
    v_none   := pg_temp.seen('lms_app', NULL, NULL, v_a_id, v_b_id, v_t_id, v_tx, false);
    v_vnone  := pg_temp.seen('lms_app', NULL, NULL, v_a_id, v_b_id, v_t_id, v_tx, true);
    v_owner  := pg_temp.seen('lms_owner', NULL, NULL, v_a_id, v_b_id, v_t_id, v_tx, false);
    v_report := pg_temp.seen('lms_report', NULL, NULL, v_a_id, v_b_id, v_t_id, v_tx, true);
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(31, 'row level security on: a student or teacher sees only their own requests, loans, fines and messages (tables and views); staff and the system see all',
    v_a = '1/1/1/1' AND v_b = '1/1/1/1' AND v_t = '1/1/1/1' AND v_va = '1/1/1/1' AND v_vt = '1/1/1/1'
      AND v_staff = '3/3/3/3' AND v_system = '3/3/3/3' AND v_none = '0/0/0/0' AND v_vnone = '0/0/0/0' AND v_owner = '0/0/0/0' AND v_report = '3/3/3/3',
    format('student A %s | student B %s | teacher %s | A via the views %s | teacher via the views %s | staff %s | system %s | nobody known %s (views %s) | the table owner with no actor %s (FORCE) | report role %s',
           v_a, v_b, v_t, v_va, v_vt, v_staff, v_system, v_none, v_vnone, v_owner, v_report));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(31, 'row level security on: a student or teacher sees only their own requests, loans, fines and messages (tables and views); staff and the system see all', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 32. row level security on: the routines still work for each kind of person, and writes for someone else are refused
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_a int; v_b int; v_c int; v_req_b int; v_own int; v_book int; v_y int; v_z int; v_xa int; v_fine_b int; v_other text := 'allowed'; v_cancel text := 'allowed'; v_cancel_state text;
  v_still text; v_noactor text := 'allowed'; v_staff_ok text := 'failed'; v_system text := 'failed'; v_member_ok boolean := false;
BEGIN
  BEGIN
    PERFORM pg_temp.rls_people('t32');
    v_a := pg_temp.id('t32a'); v_b := pg_temp.id('t32b'); v_c := pg_temp.new_student('t32c');
    SELECT request_id INTO v_req_b FROM book_request WHERE student_id = v_b;
    v_xa := pg_temp.id('t32xa');
    SELECT fine_id INTO v_fine_b FROM fine WHERE transaction_id = pg_temp.id('t32xb');
    UPDATE security_switch SET is_on = true WHERE switch_name = 'rls';
    v_book := pg_temp.new_book('t32x', 5, 100); v_y := pg_temp.new_book('t32y', 5, 100); v_z := pg_temp.new_book('t32z', 5, 100);

    -- A student asks for a book for themselves: the INSERT ... RETURNING inside the routine passes the policy.
    SET LOCAL ROLE lms_app;
    PERFORM set_config('app.actor_type', 'student', true), set_config('app.actor_id', v_c::text, true);
    v_own := fn_create_request(v_c, NULL, v_book);
    v_member_ok := v_own IS NOT NULL;
    -- Someone else's request cannot be cancelled: it does not exist for this student.
    BEGIN PERFORM fn_cancel_request(v_req_b, 'student', v_c, NULL);
    EXCEPTION WHEN OTHERS THEN v_cancel := 'refused'; GET STACKED DIAGNOSTICS v_cancel_state = RETURNED_SQLSTATE; END;
    RESET ROLE;
    SELECT status INTO v_still FROM book_request WHERE request_id = v_req_b;

    -- The table owner (who runs every routine) cannot write a row for another member, nor without knowing who acts.
    SET LOCAL ROLE lms_owner;
    PERFORM set_config('app.actor_type', 'student', true), set_config('app.actor_id', v_a::text, true);
    BEGIN INSERT INTO book_request (student_id, book_id) VALUES (v_b, v_y);
    EXCEPTION WHEN insufficient_privilege THEN v_other := 'blocked'; END;
    PERFORM set_config('app.actor_type', '', true), set_config('app.actor_id', '', true);
    BEGIN INSERT INTO book_request (student_id, book_id) VALUES (v_b, v_z);
    EXCEPTION WHEN insufficient_privilege THEN v_noactor := 'blocked'; END;
    RESET ROLE;

    -- Staff do their normal work through the routines, and the system routine still runs.
    SET LOCAL ROLE lms_app;
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_lib::text, true);
    PERFORM pg_temp.give_back(v_xa, v_lib, 'good');
    PERFORM fn_pay_fine(v_fine_b, v_lib);
    v_staff_ok := 'worked';
    PERFORM mark_overdue_transactions();
    v_system := 'worked';
    RESET ROLE;
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(32, 'row level security on: a student can still request for themselves; another member''s row and a request with no actor are refused; staff routines and mark_overdue_transactions still work',
    v_member_ok AND v_cancel = 'refused' AND v_cancel_state = 'LM002' AND v_still IN ('pending', 'approved')
      AND v_other = 'blocked' AND v_noactor = 'blocked' AND v_staff_ok = 'worked' AND v_system = 'worked',
    format('own request %s | cancelling another member''s request %s (%s), it is still %s | insert for another member as the owner %s | insert with no actor %s | staff return and pay %s | mark_overdue_transactions %s',
           v_member_ok, v_cancel, v_cancel_state, v_still, v_other, v_noactor, v_staff_ok, v_system));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(32, 'row level security on: a student can still request for themselves; another member''s row and a request with no actor are refused; staff routines and mark_overdue_transactions still work', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 33. business hours: outside the desk hours a librarian cannot record loans, returns or fines; admins and the system can
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_admin int := pg_temp.id('admin');
  v_a int; v_c int; v_s int; v_off text := 'allowed'; v_closed text := 'allowed'; v_msg text; v_admin_ok text := 'failed'; v_direct text := 'allowed';
  v_system_direct text := 'blocked'; v_member int; v_open text := 'failed'; v_switched_off text := 'failed'; v_bad boolean;
  v_issue text := 'allowed'; v_fine text := 'allowed';
  v_x1 int; v_x2 int; v_x3 int; v_x4 int; v_x5 int; v_x6 int;
BEGIN
  BEGIN
    PERFORM pg_temp.rls_people('t33');
    v_a := pg_temp.id('t33a'); v_c := pg_temp.new_student('t33c'); v_s := pg_temp.new_book('t33s', 5, 100);
    v_x1 := pg_temp.id('t33xa'); v_x2 := pg_temp.id('t33xb'); v_x3 := pg_temp.id('t33xt');
    v_x4 := pg_temp.issue(v_c, NULL, pg_temp.new_book('t33p', 5, 100), v_lib);
    v_x5 := pg_temp.issue(v_c, NULL, pg_temp.new_book('t33q', 5, 100), v_lib);
    v_x6 := pg_temp.issue(v_c, NULL, pg_temp.new_book('t33r', 5, 100), v_lib);

    -- Closed: today's weekday is not a working day (all day, whatever the clock says).
    UPDATE library_setting SET setting_value = ((extract(isodow FROM now() AT TIME ZONE 'Asia/Manila')::int % 7) + 1)::text WHERE setting_key = 'shift_days';
    UPDATE library_setting SET setting_value = '00:00' WHERE setting_key = 'shift_start';
    UPDATE library_setting SET setting_value = '24:00' WHERE setting_key = 'shift_end';

    -- The rule is off: a librarian works as before.
    SET LOCAL ROLE lms_app;
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_lib::text, true);
    PERFORM pg_temp.give_back(v_x1, v_lib, 'good');
    v_off := 'worked';
    RESET ROLE;

    UPDATE security_switch SET is_on = true WHERE switch_name = 'shift';

    SET LOCAL ROLE lms_app;
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_lib::text, true);
    BEGIN PERFORM pg_temp.give_back(v_x2, v_lib, 'good');
    EXCEPTION WHEN SQLSTATE 'LM004' THEN GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT; v_closed := 'refused'; END;
    BEGIN PERFORM pg_temp.issue(v_c, NULL, v_s, v_lib);
    EXCEPTION WHEN SQLSTATE 'LM004' THEN v_issue := 'refused'; END;
    BEGIN PERFORM fn_create_fine(v_x3, 'damaged', 20, v_lib);
    EXCEPTION WHEN SQLSTATE 'LM004' THEN v_fine := 'refused'; END;
    -- A member still reads their own loans at night (the rule is on writes only).
    PERFORM set_config('app.actor_type', 'student', true), set_config('app.actor_id', v_a::text, true);
    v_member := (SELECT count(*) FROM "transaction" WHERE student_id = v_a);
    -- An admin is exempt.
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_admin::text, true);
    PERFORM pg_temp.give_back(v_x2, v_admin, 'good');
    v_admin_ok := 'worked';
    RESET ROLE;

    -- Even if a routine forgot the friendly check, the policy refuses the row: the owner runs the routines.
    SET LOCAL ROLE lms_owner;
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_lib::text, true);
    BEGIN UPDATE "transaction" SET due_date = due_date WHERE transaction_id = v_x4;
    EXCEPTION WHEN insufficient_privilege THEN v_direct := 'blocked'; END;
    PERFORM set_config('app.actor_type', 'system', true), set_config('app.actor_id', '', true);
    UPDATE "transaction" SET due_date = due_date WHERE transaction_id = v_x4;
    v_system_direct := 'allowed';
    RESET ROLE;

    -- Open all day: the librarian is fine.
    UPDATE library_setting SET setting_value = '1,2,3,4,5,6,7' WHERE setting_key = 'shift_days';
    SET LOCAL ROLE lms_app;
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_lib::text, true);
    PERFORM pg_temp.give_back(v_x4, v_lib, 'good');
    v_open := 'worked';
    RESET ROLE;

    -- Closed again, but the rule is switched off: fine again.
    UPDATE library_setting SET setting_value = ((extract(isodow FROM now() AT TIME ZONE 'Asia/Manila')::int % 7) + 1)::text WHERE setting_key = 'shift_days';
    UPDATE security_switch SET is_on = false WHERE switch_name = 'shift';
    SET LOCAL ROLE lms_app;
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_lib::text, true);
    PERFORM pg_temp.give_back(v_x5, v_lib, 'good');
    v_switched_off := 'worked';
    RESET ROLE;

    -- A malformed setting never raises and never opens or closes everything: it falls back to the defaults.
    UPDATE library_setting SET setting_value = 'banana' WHERE setting_key IN ('shift_start', 'shift_days');
    v_bad := fn_within_shift() IS NOT NULL;
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(33, 'business hours: outside the desk hours a librarian cannot issue, return or fine; an admin, the system and the switch-off still can; members still read',
    v_off = 'worked' AND v_closed = 'refused' AND v_msg LIKE '%desk is closed%' AND v_issue = 'refused' AND v_fine = 'refused'
      AND v_member >= 1 AND v_admin_ok = 'worked' AND v_direct = 'blocked' AND v_system_direct = 'allowed'
      AND v_open = 'worked' AND v_switched_off = 'worked' AND v_bad,
    format('rule off %s | closed: return %s, issue %s, fine %s (%s) | a member reads %s of their own loans | admin %s | policy alone, librarian %s, system %s | open all day %s | closed but switched off %s | malformed setting %s',
           v_off, v_closed, v_issue, v_fine, v_msg, v_member, v_admin_ok, v_direct, v_system_direct, v_open, v_switched_off, v_bad));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(33, 'business hours: outside the desk hours a librarian cannot issue, return or fine; an admin, the system and the switch-off still can; members still read', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 34. Doc 1 routines (04c_5_transaction_pugnaria.sql): borrow_book, view_transactions, return_book, mark_overdue_transactions
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_s int := pg_temp.new_student('t34');
  v_s2 int := pg_temp.new_student('t34b');   -- the first one owes a fine by then
  v_t int;
  v_b1 int := pg_temp.new_book('t34a', 5, 100);
  v_b2 int := pg_temp.new_book('t34b', 5, 100);
  v_b3 int := pg_temp.new_book('t34c', 5, 100);
  v_b4 int := pg_temp.new_book('t34d', 5, 100);
  v_x1 int; v_x2 int; v_x3 int; v_xt int; v_fine int; v_fine2 int;
  v_ok_borrow boolean; v_ok_due boolean; v_past text := 'allowed'; v_far text := 'allowed'; v_teacher boolean;
  v_view_case int; v_view_search int; v_cols boolean;
  v_ret boolean; v_late boolean; v_noactor text := 'allowed'; v_actor_ret boolean;
  v_expected int; v_marked int; v_again int; v_status text; v_system boolean;
BEGIN
  BEGIN
    INSERT INTO teacher (first_name, last_name, department, email, password_hash)
    VALUES ('Test', 'T34TEACHER', 'Testing', 't34t.' || txid_current() || '@test.example', '!') RETURNING teacher_id INTO v_t;

    -- borrow_book: a procedure with an INOUT id; one copy leaves the shelf; the loan is 'borrowed' with the default period.
    CALL borrow_book(v_s, v_b1, v_lib, NULL, v_x1);
    v_ok_borrow := v_x1 IS NOT NULL AND pg_temp.avail(v_b1) = 4
      AND (SELECT status = 'borrowed' AND due_date = current_date + fn_setting_int('loan_days_student', 14) AND student_id = v_s AND staff_id = v_lib
             FROM transaction WHERE transaction_id = v_x1);
    -- ... with the due date the caller chose
    CALL borrow_book(v_s, v_b2, v_lib, current_date + 7, v_x2);
    v_ok_due := (SELECT due_date = current_date + 7 FROM transaction WHERE transaction_id = v_x2);
    -- ... refused: a due date in the past, or beyond 180 days
    BEGIN CALL borrow_book(v_s, v_b3, v_lib, current_date - 1, v_x3);
    EXCEPTION WHEN SQLSTATE 'LM001' THEN v_past := 'refused'; END;
    BEGIN CALL borrow_book(v_s, v_b3, v_lib, current_date + 181, v_x3);
    EXCEPTION WHEN SQLSTATE 'LM001' THEN v_far := 'refused'; END;
    -- ... a teacher borrows with the extra last argument
    CALL borrow_book(NULL, v_b3, v_lib, NULL, v_xt, v_t);
    v_teacher := (SELECT teacher_id = v_t AND student_id IS NULL FROM transaction WHERE transaction_id = v_xt);

    -- view_transactions: the status in any case, a search on the borrower or the title
    SELECT count(*) INTO v_view_case FROM view_transactions('BoRRowed', 'T34');
    SELECT count(*) INTO v_view_search FROM view_transactions('all', 'Test book t34a');
    v_cols := (SELECT bool_and(borrower_name IS NOT NULL AND book_title IS NOT NULL AND issued_by_name IS NOT NULL) FROM view_transactions('all', 'T34'));

    -- return_book: 'returned', the copy comes back, no fine when on time; INOUT p_fine_id is NULL then
    CALL return_book(v_x1, v_lib, 'good', NULL, v_fine);
    v_ret := v_fine IS NULL AND pg_temp.avail(v_b1) = 5 AND (SELECT status = 'returned' AND date_returned = current_date FROM transaction WHERE transaction_id = v_x1);
    -- late: an overdue fine is made and its id comes back
    UPDATE transaction SET date_borrowed = current_date - 20, due_date = current_date - 6 WHERE transaction_id = v_x2;
    CALL return_book(v_x2, v_lib, 'good', NULL, v_fine2);
    v_late := v_fine2 IS NOT NULL AND (SELECT amount = round(6 * fn_setting_num('fine_per_day', 10), 2) AND fine_type = 'overdue' FROM fine WHERE fine_id = v_fine2);
    -- with only the loan id the signed-in staff member is used; with nobody known it is refused
    BEGIN EXECUTE format('CALL return_book(%s)', v_xt); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_noactor := 'refused'; END;
    PERFORM pg_temp.act('staff', v_lib);
    EXECUTE format('CALL return_book(%s)', v_xt);   -- the one-argument call of the document
    v_actor_ret := (SELECT status = 'returned' FROM transaction WHERE transaction_id = v_xt);
    PERFORM pg_temp.act('', NULL);

    -- mark_overdue_transactions: how many changed, done by the system
    CALL borrow_book(v_s2, v_b4, v_lib, NULL, v_x3);
    UPDATE transaction SET date_borrowed = current_date - 30, due_date = current_date - 2 WHERE transaction_id = v_x3;
    SELECT count(*) INTO v_expected FROM transaction WHERE status = 'borrowed' AND due_date < current_date;
    v_marked := mark_overdue_transactions();
    SELECT status INTO v_status FROM transaction WHERE transaction_id = v_x3;
    v_again := mark_overdue_transactions();
    v_system := EXISTS (SELECT 1 FROM audit_logs WHERE table_name = 'transaction' AND record_id = v_x3::text AND action = 'update'
                          AND actor_type = 'system' AND detail -> 'status' ->> 'new' = 'overdue');
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(34, 'Doc 1: borrow_book, view_transactions, return_book and mark_overdue_transactions work as the document says, with the extras optional',
    v_ok_borrow AND v_ok_due AND v_past = 'refused' AND v_far = 'refused' AND v_teacher
      AND v_view_case >= 2 AND v_view_search = 1 AND v_cols
      AND v_ret AND v_late AND v_noactor = 'refused' AND v_actor_ret
      AND v_marked = v_expected AND v_expected >= 1 AND v_status = 'overdue' AND v_again = 0 AND v_system,
    format('borrow_book: default due and one copy off the shelf %s, own due date %s, past date %s, 181 days %s, teacher %s | view_transactions: "BoRRowed" + search %s rows, by title %s, joined names %s | '
           'return_book: on time %s, late fine id %s, no staff and nobody signed in %s, signed-in staff %s | mark_overdue_transactions: changed %s of %s, status %s, again %s, audited as the system %s',
           v_ok_borrow, v_ok_due, v_past, v_far, v_teacher, v_view_case, v_view_search, v_cols, v_ret, v_late, v_noactor, v_actor_ret,
           v_marked, v_expected, v_status, v_again, v_system));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(34, 'Doc 1: borrow_book, view_transactions, return_book and mark_overdue_transactions work as the document says, with the extras optional', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 35. Doc 1: delete_wrong_transaction removes a mistaken loan, and only that
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_admin int := pg_temp.id('admin');
  v_s1 int := pg_temp.new_student('t35a');
  v_s2 int := pg_temp.new_student('t35b');
  v_s3 int := pg_temp.new_student('t35c');
  v_s4 int := pg_temp.new_student('t35d');
  v_s5 int := pg_temp.new_student('t35e');
  v_b1 int := pg_temp.new_book('t35a', 5, 100);
  v_b2 int := pg_temp.new_book('t35b', 5, 100);
  v_b3 int := pg_temp.new_book('t35c', 5, 100);
  v_b4 int := pg_temp.new_book('t35d', 5, 100);
  v_b5 int := pg_temp.new_book('t35e', 5, 100);
  v_x1 int; v_x2 int; v_x3 int; v_x4 int; v_x5 int; v_req int; v_fine int;
  v_librarian text := 'allowed'; v_still boolean; v_gone boolean; v_avail_back boolean; v_audit boolean;
  v_returned text := 'allowed'; v_fined text := 'allowed'; v_lost text := 'allowed'; v_missing text := 'allowed';
  v_req_ok boolean; v_onearg boolean; v_app text := 'allowed'; v_app_direct text := 'allowed'; v_owner boolean;
BEGIN
  BEGIN
    CALL borrow_book(v_s1, v_b1, v_lib, NULL, v_x1);
    -- a librarian may not (admin only), and the loan stays
    BEGIN CALL delete_wrong_transaction(v_x1, v_lib); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_librarian := 'refused'; END;
    v_still := EXISTS (SELECT 1 FROM transaction WHERE transaction_id = v_x1) AND pg_temp.avail(v_b1) = 4;
    -- an admin may: the loan is gone, the copy is back, and the audit row says who deleted what
    CALL delete_wrong_transaction(v_x1, v_admin);
    v_gone := NOT EXISTS (SELECT 1 FROM transaction WHERE transaction_id = v_x1);
    v_avail_back := pg_temp.avail(v_b1) = 5;
    v_audit := EXISTS (SELECT 1 FROM audit_logs WHERE table_name = 'transaction' AND action = 'delete' AND record_id = v_x1::text
                         AND actor_type = 'staff' AND actor_id = v_admin AND (detail ->> 'student_id')::int = v_s1);

    -- history stays: a returned loan, a loan with a fine, a lost loan, and a loan that does not exist
    CALL borrow_book(v_s2, v_b2, v_lib, NULL, v_x2);
    CALL return_book(v_x2, v_lib, 'good', NULL, v_fine);
    BEGIN CALL delete_wrong_transaction(v_x2, v_admin); EXCEPTION WHEN SQLSTATE 'LM001' THEN v_returned := 'refused'; END;
    CALL borrow_book(v_s3, v_b3, v_lib, NULL, v_x3);
    PERFORM fn_create_fine(v_x3, 'damaged', 20, v_lib);
    BEGIN CALL delete_wrong_transaction(v_x3, v_admin); EXCEPTION WHEN SQLSTATE 'LM001' THEN v_fined := 'refused'; END;
    CALL borrow_book(v_s4, v_b4, v_lib, NULL, v_x4);
    CALL return_book(v_x4, v_lib, 'lost', NULL, v_fine);
    BEGIN CALL delete_wrong_transaction(v_x4, v_admin); EXCEPTION WHEN SQLSTATE 'LM001' THEN v_lost := 'refused'; END;
    BEGIN CALL delete_wrong_transaction(-1, v_admin); EXCEPTION WHEN SQLSTATE 'LM002' THEN v_missing := 'refused'; END;

    -- a loan that came from a request: the request is cancelled with a note, not left "fulfilled" with no loan
    INSERT INTO book_request (student_id, book_id, status, decided_by_id, date_decided) VALUES (v_s5, v_b5, 'fulfilled', v_lib, now())
      RETURNING request_id INTO v_req;
    UPDATE book SET copies_available = copies_available - 1 WHERE book_id = v_b5;
    INSERT INTO transaction (student_id, book_id, staff_id, request_id, date_borrowed, due_date, status)
      VALUES (v_s5, v_b5, v_lib, v_req, current_date, current_date + 14, 'borrowed') RETURNING transaction_id INTO v_x5;
    PERFORM pg_temp.act('staff', v_admin);
    EXECUTE format('CALL delete_wrong_transaction(%s)', v_x5);   -- the one-argument call of the document, signed-in admin
    PERFORM pg_temp.act('', NULL);
    v_onearg := NOT EXISTS (SELECT 1 FROM transaction WHERE transaction_id = v_x5) AND pg_temp.avail(v_b5) = 5;
    v_req_ok := (SELECT status = 'cancelled' AND decision_note LIKE '%mistake%' FROM book_request WHERE request_id = v_req);

    -- the site's role cannot run the procedure (no page calls it; 05_roles.sql) and cannot delete a loan directly;
    -- lms_owner (like a superuser in pgAdmin) still can
    CALL borrow_book(v_s1, v_b1, v_lib, NULL, v_x1);
    SET LOCAL ROLE lms_app;
    BEGIN CALL delete_wrong_transaction(v_x1, v_admin); EXCEPTION WHEN insufficient_privilege THEN v_app := 'refused'; END;
    BEGIN DELETE FROM lms."transaction" WHERE false; EXCEPTION WHEN insufficient_privilege THEN v_app_direct := 'blocked'; END;
    RESET ROLE;
    SET LOCAL ROLE lms_owner;
    CALL delete_wrong_transaction(v_x1, v_admin);
    RESET ROLE;
    v_owner := NOT EXISTS (SELECT 1 FROM transaction WHERE transaction_id = v_x1);
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(35, 'Doc 1: delete_wrong_transaction deletes a mistaken loan (admin, not returned, no fine), gives the copy back and is audited; history stays',
    v_librarian = 'refused' AND v_still AND v_gone AND v_avail_back AND v_audit
      AND v_returned = 'refused' AND v_fined = 'refused' AND v_lost = 'refused' AND v_missing = 'refused'
      AND v_onearg AND v_req_ok AND v_app = 'refused' AND v_app_direct = 'blocked' AND v_owner,
    format('a librarian %s (loan kept %s) | an admin: loan gone %s, copy back %s, audit row with the admin %s | returned loan %s, loan with a fine %s, lost loan %s, no such loan %s | '
           'one-argument call by the signed-in admin %s, request cancelled with a note %s | lms_app runs the procedure: %s (want refused), direct delete %s, lms_owner deletes the loan %s',
           v_librarian, v_still, v_gone, v_avail_back, v_audit, v_returned, v_fined, v_lost, v_missing, v_onearg, v_req_ok, v_app, v_app_direct, v_owner));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(35, 'Doc 1: delete_wrong_transaction deletes a mistaken loan (admin, not returned, no fine), gives the copy back and is audited; history stays', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 36. Doc 3: fn_delete_book and fn_delete_fine (admin only, no history)
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_admin int := pg_temp.id('admin');
  v_s int := pg_temp.new_student('t36');
  v_s2 int := pg_temp.new_student('t36b');
  v_free int := pg_temp.new_book('t36free', 3, 100);
  v_used int := pg_temp.new_book('t36used', 3, 100);
  v_asked int := pg_temp.new_book('t36asked', 3, 100);
  v_x int; v_f1 int; v_f2 int; v_f3 int;
  v_lib_book text := 'allowed'; v_book_gone boolean; v_book_audit boolean; v_loan_book text := 'allowed'; v_req_book text := 'allowed'; v_missing_book text := 'allowed';
  v_lib_fine text := 'allowed'; v_fine_gone boolean; v_fine_audit boolean; v_paid text := 'allowed'; v_waived text := 'allowed'; v_missing_fine text := 'allowed';
  v_onearg boolean;
BEGIN
  BEGIN
    -- fn_delete_book
    BEGIN PERFORM fn_delete_book(v_free, v_lib); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_lib_book := 'refused'; END;
    PERFORM fn_delete_book(v_free, v_admin);
    v_book_gone := NOT EXISTS (SELECT 1 FROM book WHERE book_id = v_free);
    v_book_audit := EXISTS (SELECT 1 FROM audit_logs WHERE table_name = 'book' AND action = 'delete' AND record_id = v_free::text
                              AND actor_type = 'staff' AND actor_id = v_admin);
    CALL borrow_book(v_s, v_used, v_lib, NULL, v_x);
    BEGIN PERFORM fn_delete_book(v_used, v_admin); EXCEPTION WHEN SQLSTATE 'LM001' THEN v_loan_book := 'refused'; END;
    PERFORM fn_create_request(v_s2, NULL, v_asked);
    BEGIN PERFORM fn_delete_book(v_asked, v_admin); EXCEPTION WHEN SQLSTATE 'LM001' THEN v_req_book := 'refused'; END;
    BEGIN PERFORM fn_delete_book(-1, v_admin); EXCEPTION WHEN SQLSTATE 'LM002' THEN v_missing_book := 'refused'; END;

    -- fn_delete_fine: unpaid only
    v_f1 := fn_create_fine(v_x, 'damaged', 30, v_lib);
    PERFORM pg_temp.give_back(v_x, v_lib, 'good');   -- a lost or overdue fine can be added by hand only once the loan is back
    v_f2 := fn_create_fine(v_x, 'lost', 40, v_lib);
    v_f3 := fn_create_fine(v_x, 'overdue', 50, v_lib);
    PERFORM fn_pay_fine(v_f2, v_lib);
    PERFORM fn_waive_fine(v_f3, v_admin, 'test');
    BEGIN PERFORM fn_delete_fine(v_f1, v_lib); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_lib_fine := 'refused'; END;
    BEGIN PERFORM fn_delete_fine(v_f2, v_admin); EXCEPTION WHEN SQLSTATE 'LM001' THEN v_paid := 'refused'; END;
    BEGIN PERFORM fn_delete_fine(v_f3, v_admin); EXCEPTION WHEN SQLSTATE 'LM001' THEN v_waived := 'refused'; END;
    BEGIN PERFORM fn_delete_fine(-1, v_admin); EXCEPTION WHEN SQLSTATE 'LM002' THEN v_missing_fine := 'refused'; END;
    PERFORM pg_temp.act('staff', v_admin);
    PERFORM fn_delete_fine(v_f1);                       -- the signed-in admin, no staff id given
    PERFORM pg_temp.act('', NULL);
    v_onearg := NOT EXISTS (SELECT 1 FROM fine WHERE fine_id = v_f1);
    v_fine_gone := EXISTS (SELECT 1 FROM fine WHERE fine_id IN (v_f2, v_f3));   -- the paid and the waived one are still there
    v_fine_audit := EXISTS (SELECT 1 FROM audit_logs WHERE table_name = 'fine' AND action = 'delete' AND record_id = v_f1::text
                              AND actor_type = 'staff' AND actor_id = v_admin);
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(36, 'Doc 3: fn_delete_book and fn_delete_fine delete only for an admin and only without history, and the delete is audited as the admin',
    v_lib_book = 'refused' AND v_book_gone AND v_book_audit AND v_loan_book = 'refused' AND v_req_book = 'refused' AND v_missing_book = 'refused'
      AND v_lib_fine = 'refused' AND v_paid = 'refused' AND v_waived = 'refused' AND v_missing_fine = 'refused' AND v_onearg AND v_fine_gone AND v_fine_audit,
    format('book: a librarian %s, an admin deleted it %s (audited %s), a title with a loan %s, with a request %s, no such book %s | '
           'fine: a librarian %s, a paid fine %s, a waived fine %s, no such fine %s, the signed-in admin deleted an unpaid one %s (audited %s, the paid and waived ones stayed %s)',
           v_lib_book, v_book_gone, v_book_audit, v_loan_book, v_req_book, v_missing_book, v_lib_fine, v_paid, v_waived, v_missing_fine, v_onearg, v_fine_audit, v_fine_gone));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(36, 'Doc 3: fn_delete_book and fn_delete_fine delete only for an admin and only without history, and the delete is audited as the admin', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 37. Doc 2 names: register_user, authenticate_user, generate_otp, verify_otp and audit_logs
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_email text := 'doc2.' || txid_current() || '@test.example';
  v_pw text := 'Doc2-Alias-Pass1';
  r record; v_id int; v_reg text; v_hash text; v_dup text; v_ok text; v_bad text; v_kind text; v_kind_code text;
  v_otp text; v_code text; v_verify text; v_again text;
  v_table boolean; v_priv boolean; v_app text := 'allowed'; v_app_read text := 'blocked'; v_app_update text := 'allowed'; v_app_delete text := 'allowed'; v_n bigint;
BEGIN
  SELECT status, user_id INTO r FROM register_user('student', 'Doc', NULL, 'Two', v_email, v_pw, 'BSIT', 2, NULL, NULL, '10.37.0.1');
  v_reg := r.status; v_id := r.user_id;
  SELECT left(password_hash, 7) INTO v_hash FROM student WHERE student_id = v_id;
  SELECT status INTO v_dup FROM register_user('student', 'Doc', NULL, 'Again', v_email, v_pw, 'BSIT', 2, NULL, NULL, NULL);
  SELECT status INTO v_ok FROM authenticate_user(v_email, '10.37.0.2', 'member', v_pw);
  SELECT status INTO v_bad FROM authenticate_user(v_email, '10.37.0.2', 'member', v_pw || 'x');
  SELECT status, error_code INTO v_kind, v_kind_code FROM authenticate_user(v_email, '10.37.0.2', 'banana', v_pw);
  SELECT status, code INTO v_otp, v_code FROM generate_otp('student', v_id, '10.37.0.2');
  SELECT status INTO v_verify FROM verify_otp('student', v_id, v_code, '10.37.0.2');
  SELECT status INTO v_again FROM verify_otp('student', v_id, v_code, '10.37.0.2');

  -- audit_logs is the audit trail itself: a table (not a view) with rows in it
  SELECT count(*) INTO v_n FROM audit_logs;
  v_table := (SELECT c.relkind = 'r' FROM pg_class c WHERE c.oid = to_regclass('lms.audit_logs')) AND v_n > 0;

  -- the site's role can run all four (05_roles.sql grants the whole schema) and really sign in; it can read audit_logs but not change it
  SELECT count(*) = 4 AND bool_and(has_function_privilege('lms_app', p.oid, 'EXECUTE')) INTO v_priv
    FROM pg_proc p WHERE p.pronamespace = 'lms'::regnamespace AND p.proname IN ('register_user', 'authenticate_user', 'generate_otp', 'verify_otp');
  SET LOCAL ROLE lms_app;
  PERFORM status FROM authenticate_user(v_email, '10.37.0.4', 'member', v_pw);
  v_app := 'worked';
  PERFORM count(*) FROM lms.audit_logs;
  v_app_read := 'allowed';
  BEGIN UPDATE lms.audit_logs SET action = 'x' WHERE false; EXCEPTION WHEN insufficient_privilege THEN v_app_update := 'blocked'; END;
  BEGIN DELETE FROM lms.audit_logs WHERE false; EXCEPTION WHEN insufficient_privilege THEN v_app_delete := 'blocked'; END;
  RESET ROLE;

  PERFORM pg_temp.record(37, 'Doc 2 names: register_user, authenticate_user, generate_otp and verify_otp are the real routines (pgcrypto hash, duplicate refused, right and wrong password, bad kind, code round trip), lms_app may run all four, and audit_logs is the audit trail',
    v_reg = 'ok' AND v_hash = '$2a$12$' AND v_dup = 'rule' AND v_ok = 'ok' AND v_bad = 'wrong' AND v_kind = 'error' AND v_kind_code = 'LM001'
      AND v_otp = 'ok' AND v_verify = 'ok' AND v_again = 'expired' AND v_priv AND v_table AND v_app = 'worked'
      AND v_app_read = 'allowed' AND v_app_update = 'blocked' AND v_app_delete = 'blocked',
    format('register_user %s (hash %s), duplicate %s | authenticate_user: right %s, wrong %s, bad kind %s (%s) | generate_otp %s, verify_otp %s, again %s | lms_app may run all four %s, sign-in as lms_app %s | audit_logs is a table with %s rows %s, lms_app: read %s, UPDATE %s, DELETE %s',
           v_reg, v_hash, v_dup, v_ok, v_bad, v_kind, v_kind_code, v_otp, v_verify, v_again, v_priv, v_app, v_n, v_table, v_app_read, v_app_update, v_app_delete));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(37, 'Doc 2 names: register_user, authenticate_user, generate_otp and verify_otp are the real routines (pgcrypto hash, duplicate refused, right and wrong password, bad kind, code round trip), lms_app may run all four, and audit_logs is the audit trail', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 38. fines: an overdue or lost fine is added by hand only once the loan is back; the return makes its own overdue fine safely
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_book int := pg_temp.new_book('t38', 5, 500);
  v_xa int; v_xb int; v_xc int; v_xd int; v_xe int;
  v_i text; v_ii text; v_iii int;
  v_late_manual text; v_late_ret text := 'failed'; v_late_n int; v_late_amt numeric;
  v_legacy_ret text := 'failed'; v_legacy_n int; v_legacy_status text;
  v_lost_dup text; v_lost_n int; v_ok1 int; v_ok2 text; v_ok_n int;
BEGIN
  BEGIN
    PERFORM pg_temp.act('staff', v_lib);
    -- (i) (ii) (iii) a loan that is still out: no overdue or lost fine by hand, a damaged one is fine
    v_xa := pg_temp.issue(pg_temp.new_student('t38a'), NULL, v_book, v_lib);
    BEGIN PERFORM fn_create_fine(v_xa, 'overdue', 30, v_lib);
    EXCEPTION WHEN SQLSTATE 'LM001' THEN v_i := SQLERRM; END;
    BEGIN PERFORM fn_create_fine(v_xa, 'lost', 500, v_lib);
    EXCEPTION WHEN SQLSTATE 'LM001' THEN v_ii := SQLERRM; END;
    v_iii := fn_create_fine(v_xa, 'damaged', 50, v_lib);

    -- (iv) a late loan: the hand-made overdue fine is refused, then the return makes the overdue fine, once
    v_xb := pg_temp.issue(pg_temp.new_student('t38b'), NULL, v_book, v_lib);
    UPDATE transaction SET date_borrowed = current_date - 18, due_date = current_date - 4 WHERE transaction_id = v_xb;
    BEGIN PERFORM fn_create_fine(v_xb, 'overdue', 30, v_lib);
    EXCEPTION WHEN SQLSTATE 'LM001' THEN v_late_manual := SQLERRM; END;
    BEGIN PERFORM pg_temp.give_back(v_xb, v_lib, 'good'); v_late_ret := 'worked';
    EXCEPTION WHEN OTHERS THEN v_late_ret := SQLERRM; END;
    SELECT count(*), max(amount) INTO v_late_n, v_late_amt FROM fine WHERE transaction_id = v_xb AND fine_type = 'overdue';
    -- (iv) again for a loan that already has an overdue fine (as the old bug left it, the loan marked overdue): the return still works
    v_xc := pg_temp.issue(pg_temp.new_student('t38c'), NULL, v_book, v_lib);
    UPDATE transaction SET date_borrowed = current_date - 18, due_date = current_date - 4, status = 'overdue' WHERE transaction_id = v_xc;
    INSERT INTO fine (transaction_id, fine_type, amount) VALUES (v_xc, 'overdue', 40);
    BEGIN PERFORM pg_temp.give_back(v_xc, v_lib, 'good'); v_legacy_ret := 'worked';
    EXCEPTION WHEN OTHERS THEN v_legacy_ret := SQLERRM; END;
    SELECT count(*) INTO v_legacy_n FROM fine WHERE transaction_id = v_xc AND fine_type = 'overdue';
    SELECT status INTO v_legacy_status FROM transaction WHERE transaction_id = v_xc;

    -- (v) a loan returned as lost already has its lost fine: a second one by hand is refused
    v_xd := pg_temp.issue(pg_temp.new_student('t38d'), NULL, v_book, v_lib);
    PERFORM pg_temp.give_back(v_xd, v_lib, 'lost');
    BEGIN PERFORM fn_create_fine(v_xd, 'lost', 500, v_lib);
    EXCEPTION WHEN SQLSTATE 'LM001' THEN v_lost_dup := SQLERRM; END;
    SELECT count(*) INTO v_lost_n FROM fine WHERE transaction_id = v_xd AND fine_type = 'lost';

    -- (vi) a returned on-time loan: one overdue fine by hand is accepted, a second is refused
    v_xe := pg_temp.issue(pg_temp.new_student('t38e'), NULL, v_book, v_lib);
    PERFORM pg_temp.give_back(v_xe, v_lib, 'good');
    v_ok1 := fn_create_fine(v_xe, 'overdue', 30, v_lib);
    BEGIN PERFORM fn_create_fine(v_xe, 'overdue', 30, v_lib);
    EXCEPTION WHEN SQLSTATE 'LM001' THEN v_ok2 := SQLERRM; END;
    SELECT count(*) INTO v_ok_n FROM fine WHERE transaction_id = v_xe AND fine_type = 'overdue';
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(38, 'fines: an overdue or lost fine by hand only once the loan is back (one of each per loan), a damaged fine any time; the return makes its overdue fine exactly once',
    v_i LIKE '%still out%' AND v_ii LIKE '%still out%' AND v_iii IS NOT NULL
      AND v_late_manual LIKE '%still out%' AND v_late_ret = 'worked' AND v_late_n = 1 AND v_late_amt = 4 * fn_setting_num('fine_per_day', 10)
      AND v_legacy_ret = 'worked' AND v_legacy_n = 1 AND v_legacy_status = 'returned'
      AND v_lost_dup LIKE '%already has a lost fine%' AND v_lost_n = 1
      AND v_ok1 IS NOT NULL AND v_ok2 LIKE '%at most one%' AND v_ok_n = 1,
    format('out: overdue by hand %s | lost by hand %s | damaged accepted %s || late loan: overdue by hand %s | return %s, overdue fines %s of amount %s || loan with an overdue fine already: return %s, overdue fines %s, status %s || returned as lost: 2nd lost by hand %s, lost fines %s || returned on time: 1st overdue by hand %s, 2nd %s, overdue fines %s',
           coalesce(v_i, 'not refused'), coalesce(v_ii, 'not refused'), v_iii, coalesce(v_late_manual, 'not refused'), v_late_ret, v_late_n, v_late_amt,
           v_legacy_ret, v_legacy_n, v_legacy_status, coalesce(v_lost_dup, 'not refused'), v_lost_n, v_ok1, coalesce(v_ok2, 'not refused'), v_ok_n));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(38, 'fines: an overdue or lost fine by hand only once the loan is back (one of each per loan), a damaged fine any time; the return makes its overdue fine exactly once', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 39. report role: a login that was granted lms_report reads like lms_report with row level security on
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_a_id int; v_b_id int; v_t_id int; v_tx int[]; v_login text; v_report text; v_app text; v_left int;
BEGIN
  BEGIN
    PERFORM pg_temp.rls_people('t39');
    v_a_id := pg_temp.id('t39a'); v_b_id := pg_temp.id('t39b'); v_t_id := pg_temp.id('t39t');
    v_tx := ARRAY[pg_temp.id('t39xa'), pg_temp.id('t39xb'), pg_temp.id('t39xt')];
    UPDATE security_switch SET is_on = true WHERE switch_name IN ('rls', 'shift');
    CREATE ROLE t_report_login LOGIN;
    GRANT lms_report TO t_report_login;
    v_login  := pg_temp.seen('t_report_login', NULL, NULL, v_a_id, v_b_id, v_t_id, v_tx, true);
    v_report := pg_temp.seen('lms_report', NULL, NULL, v_a_id, v_b_id, v_t_id, v_tx, true);
    v_app    := pg_temp.seen('lms_app', NULL, NULL, v_a_id, v_b_id, v_t_id, v_tx, true);
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  SELECT count(*) INTO v_left FROM pg_roles WHERE rolname = 't_report_login';
  PERFORM pg_temp.record(39, 'report role: a login that was granted lms_report reads loans through the views like lms_report itself, while lms_app with no actor sees none',
    split_part(v_login, '/', 2)::int >= 1 AND v_login = v_report AND split_part(v_app, '/', 2) = '0' AND v_left = 0,
    format('login granted lms_report %s | lms_report %s | lms_app with no actor %s (requests/loans/fines/messages, via the views) | login role left behind %s',
           v_login, v_report, v_app, v_left));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(39, 'report role: a login that was granted lms_report reads loans through the views like lms_report itself, while lms_app with no actor sees none', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- Checks 40-46: the review fixes (acting as yourself, pgAdmin with no actor, the sign-in lock-out, the last admin);
-- checks 47-51 further down fix the five defects that were left (see docs/TESTS.md, "Review fixes")
-- ---------------------------------------------------------------------------

-- True when nobody is acting (the settings are empty or never set), as in pgAdmin.
CREATE FUNCTION pg_temp.no_actor() RETURNS boolean LANGUAGE sql AS $$
  SELECT coalesce(nullif(current_setting('app.actor_type', true), ''), '') = ''
     AND coalesce(nullif(current_setting('app.actor_id', true), ''), '') = ''
$$;

-- ---------------------------------------------------------------------------
-- 40. fn_check_staff: whoever is acting must be this staff member; the system and no actor at all (pgAdmin) are let through
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_admin int := pg_temp.id('admin');
  v_lib int := pg_temp.id('librarian');
  v_s int := pg_temp.new_student('t40');
  v_t int;
  v_student text; v_book text; v_teacher text; v_other text; v_no_id text; v_own text; v_nobody text; v_system text;
BEGIN
  INSERT INTO teacher (first_name, last_name, department, email, password_hash)
  VALUES ('Test', 'T40TEACHER', 'Testing', 't40t.' || txid_current() || '@test.example', '!') RETURNING teacher_id INTO v_t;
  PERFORM pg_temp.act('student', v_s);
  BEGIN PERFORM fn_check_staff(v_admin, true);
  EXCEPTION WHEN SQLSTATE 'LM004' THEN v_student := SQLERRM; END;
  BEGIN PERFORM fn_create_book(NULL, 'T40 book', 'T40 Author', 'Testing', 1, 100, v_admin);   -- a real routine, not only the helper
  EXCEPTION WHEN SQLSTATE 'LM004' THEN v_book := SQLERRM; END;
  PERFORM pg_temp.act('teacher', v_t);
  BEGIN PERFORM fn_check_staff(v_admin, true);
  EXCEPTION WHEN SQLSTATE 'LM004' THEN v_teacher := SQLERRM; END;
  PERFORM pg_temp.act('staff', v_lib);
  BEGIN PERFORM fn_check_staff(v_admin);
  EXCEPTION WHEN SQLSTATE 'LM004' THEN v_other := SQLERRM; END;
  v_own := fn_check_staff(v_lib);
  PERFORM pg_temp.act('staff', NULL);                          -- a staff actor with no id is not this staff member either
  BEGIN PERFORM fn_check_staff(v_lib);
  EXCEPTION WHEN SQLSTATE 'LM004' THEN v_no_id := SQLERRM; END;
  PERFORM pg_temp.act('', NULL);
  v_nobody := fn_check_staff(v_admin, true);
  PERFORM pg_temp.act('system', NULL);
  v_system := fn_check_staff(v_admin, true);
  PERFORM pg_temp.act('', NULL);
  PERFORM pg_temp.record(40, 'fn_check_staff: a student, a teacher or another staff member cannot pass someone else''s id; yourself, the system and no actor (pgAdmin) can',
    v_student LIKE '%act as yourself%' AND v_book LIKE '%act as yourself%' AND v_teacher LIKE '%act as yourself%'
      AND v_other LIKE '%act as yourself%' AND v_no_id LIKE '%act as yourself%'
      AND v_own = 'Test Librarian' AND v_nobody = 'Test Admin' AND v_system = 'Test Admin',
    format('student as admin: %s | student through fn_create_book: %s | teacher as admin: %s | librarian as admin: %s | staff actor with no id: %s | librarian as herself %s | no actor %s | system %s',
           coalesce(v_student, 'not refused'), coalesce(v_book, 'not refused'), coalesce(v_teacher, 'not refused'),
           coalesce(v_other, 'not refused'), coalesce(v_no_id, 'not refused'), v_own, v_nobody, v_system));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(40, 'fn_check_staff: a student, a teacher or another staff member cannot pass someone else''s id; yourself, the system and no actor (pgAdmin) can', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 41. no actor (pgAdmin) with both switches on: borrow_book and return_book work, the audit rows name the staff member,
--     and the settings are put back; a student actor is never turned into the staff member
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_admin int := pg_temp.id('admin');
  v_s int := pg_temp.new_student('t41');
  v_s2 int := pg_temp.new_student('t41b');
  v_b int := pg_temp.new_book('t41', 5, 100);
  v_x int; v_x2 int; v_fine int;
  v_loan boolean; v_loan_audit boolean; v_back1 boolean; v_ret boolean; v_ret_audit boolean; v_fine_audit boolean; v_back2 boolean;
  v_kept boolean; v_student text := 'allowed';
BEGIN
  BEGIN
    UPDATE security_switch SET is_on = true WHERE switch_name IN ('rls', 'shift');
    PERFORM pg_temp.act('', NULL);
    CALL borrow_book(v_s, v_b, v_admin, NULL, v_x);
    v_loan := v_x IS NOT NULL AND pg_temp.avail(v_b) = 4
      AND (SELECT status = 'borrowed' AND staff_id = v_admin FROM transaction WHERE transaction_id = v_x);
    v_loan_audit := EXISTS (SELECT 1 FROM audit_logs WHERE table_name = 'transaction' AND action = 'insert' AND record_id = v_x::text
                              AND actor_type = 'staff' AND actor_id = v_admin);
    v_back1 := pg_temp.no_actor();
    CALL return_book(v_x, v_admin, 'damaged', 25, v_fine);
    v_ret := v_fine IS NOT NULL AND pg_temp.avail(v_b) = 5
      AND (SELECT status = 'returned' FROM transaction WHERE transaction_id = v_x)
      AND (SELECT fine_type = 'damaged' AND amount = 25 FROM fine WHERE fine_id = v_fine);
    v_ret_audit := EXISTS (SELECT 1 FROM audit_logs WHERE table_name = 'transaction' AND action = 'update' AND record_id = v_x::text
                             AND actor_type = 'staff' AND actor_id = v_admin AND detail -> 'status' ->> 'new' = 'returned');
    v_fine_audit := EXISTS (SELECT 1 FROM audit_logs WHERE table_name = 'fine' AND action = 'insert' AND record_id = v_fine::text
                              AND actor_type = 'staff' AND actor_id = v_admin);
    v_back2 := pg_temp.no_actor();
    -- A signed-in staff member stays signed in after the call.
    PERFORM pg_temp.act('staff', v_admin);
    CALL borrow_book(v_s2, v_b, v_admin, NULL, v_x2);
    v_kept := fn_actor_type() = 'staff' AND fn_actor_id() = v_admin;
    -- A student who passes the admin's id is still refused: the routine must not turn the student into the admin.
    PERFORM pg_temp.act('student', v_s);
    BEGIN CALL borrow_book(v_s2, v_b, v_admin, NULL, v_x2);
    EXCEPTION WHEN SQLSTATE 'LM004' THEN v_student := 'refused'; END;
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(41, 'no actor (pgAdmin), RLS and desk hours on: borrow_book and return_book work, the audit rows name the staff member, the settings are put back',
    v_loan AND v_loan_audit AND v_back1 AND v_ret AND v_ret_audit AND v_fine_audit AND v_back2 AND v_kept AND v_student = 'refused',
    format('borrow_book: loan made %s, audit row names the admin %s, settings back %s | return_book (damaged): returned and fined %s, audit rows name the admin: loan %s, fine %s, settings back %s | '
           'a signed-in admin stays signed in %s | a student passing the admin''s id %s',
           v_loan, v_loan_audit, v_back1, v_ret, v_ret_audit, v_fine_audit, v_back2, v_kept, v_student));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(41, 'no actor (pgAdmin), RLS and desk hours on: borrow_book and return_book work, the audit rows name the staff member, the settings are put back', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 42. no actor (pgAdmin) with both switches on: delete_wrong_transaction, fn_delete_fine and fn_delete_book work, say the
--     right thing when they refuse, name the admin in the audit trail and put the settings back
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_admin int := pg_temp.id('admin');
  v_lib int := pg_temp.id('librarian');
  v_s1 int := pg_temp.new_student('t42a');
  v_s2 int := pg_temp.new_student('t42b');
  v_s3 int := pg_temp.new_student('t42c');
  v_free int := pg_temp.new_book('t42free', 3, 100);
  v_used int := pg_temp.new_book('t42used', 3, 100);
  v_b2 int := pg_temp.new_book('t42b', 3, 100);
  v_b3 int := pg_temp.new_book('t42c', 3, 100);
  v_keep int; v_wrong int; v_fined int; v_fine int;
  v_lib_try text := 'allowed'; v_still boolean; v_tx_gone boolean; v_copy_back boolean; v_tx_audit boolean; v_missing text := 'allowed';
  v_fine_gone boolean; v_fine_audit boolean; v_book_gone boolean; v_book_audit boolean; v_history text; v_restored boolean;
BEGIN
  BEGIN
    v_keep := pg_temp.issue(v_s1, NULL, v_used, v_lib);       -- a title with a loan
    v_wrong := pg_temp.issue(v_s2, NULL, v_b2, v_lib);        -- a loan entered by mistake
    v_fined := pg_temp.issue(v_s3, NULL, v_b3, v_lib);
    v_fine := fn_create_fine(v_fined, 'damaged', 30, v_lib);         -- an unpaid fine added by mistake
    UPDATE security_switch SET is_on = true WHERE switch_name IN ('rls', 'shift');
    PERFORM pg_temp.act('', NULL);

    BEGIN CALL delete_wrong_transaction(v_wrong, v_lib); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_lib_try := 'refused'; END;
    v_still := EXISTS (SELECT 1 FROM transaction WHERE transaction_id = v_wrong);
    CALL delete_wrong_transaction(v_wrong, v_admin);
    v_tx_gone := NOT EXISTS (SELECT 1 FROM transaction WHERE transaction_id = v_wrong);
    v_copy_back := pg_temp.avail(v_b2) = 3;
    v_tx_audit := EXISTS (SELECT 1 FROM audit_logs WHERE table_name = 'transaction' AND action = 'delete' AND record_id = v_wrong::text
                            AND actor_type = 'staff' AND actor_id = v_admin);
    BEGIN CALL delete_wrong_transaction(-1, v_admin); EXCEPTION WHEN SQLSTATE 'LM002' THEN v_missing := 'refused'; END;

    PERFORM fn_delete_fine(v_fine, v_admin);
    v_fine_gone := NOT EXISTS (SELECT 1 FROM fine WHERE fine_id = v_fine);
    v_fine_audit := EXISTS (SELECT 1 FROM audit_logs WHERE table_name = 'fine' AND action = 'delete' AND record_id = v_fine::text
                              AND actor_type = 'staff' AND actor_id = v_admin);

    PERFORM fn_delete_book(v_free, v_admin);
    v_book_gone := NOT EXISTS (SELECT 1 FROM book WHERE book_id = v_free);
    v_book_audit := EXISTS (SELECT 1 FROM audit_logs WHERE table_name = 'book' AND action = 'delete' AND record_id = v_free::text
                              AND actor_type = 'staff' AND actor_id = v_admin);
    -- A title with a loan: the rule's own sentence, not a foreign key error because the loan was hidden from the routine.
    BEGIN PERFORM fn_delete_book(v_used, v_admin); EXCEPTION WHEN SQLSTATE 'LM001' THEN v_history := SQLERRM; END;
    v_restored := pg_temp.no_actor();
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(42, 'no actor (pgAdmin), RLS and desk hours on: delete_wrong_transaction, fn_delete_fine and fn_delete_book work, refuse with their own sentences, audit the admin and put the settings back',
    v_lib_try = 'refused' AND v_still AND v_tx_gone AND v_copy_back AND v_tx_audit AND v_missing = 'refused'
      AND v_fine_gone AND v_fine_audit AND v_book_gone AND v_book_audit AND v_history LIKE '%has requests or loans%' AND v_restored,
    format('delete_wrong_transaction: a librarian %s (loan kept %s), the admin: loan gone %s, copy back %s, audited as the admin %s, no such loan %s | fn_delete_fine: gone %s, audited %s | '
           'fn_delete_book: gone %s, audited %s, a title with a loan: %s | settings back %s',
           v_lib_try, v_still, v_tx_gone, v_copy_back, v_tx_audit, v_missing, v_fine_gone, v_fine_audit, v_book_gone, v_book_audit,
           coalesce(v_history, 'not refused'), v_restored));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(42, 'no actor (pgAdmin), RLS and desk hours on: delete_wrong_transaction, fn_delete_fine and fn_delete_book work, refuse with their own sentences, audit the admin and put the settings back', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 43. fn_check_shift (by the staff id) and fn_shift_ok (by the actor) give the same answer when the actor is that staff member
-- ---------------------------------------------------------------------------
CREATE FUNCTION pg_temp.shift_agree(p_staff int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_ok boolean; v_check boolean := true;
BEGIN
  PERFORM pg_temp.act('staff', p_staff);
  v_ok := fn_shift_ok();
  BEGIN PERFORM fn_check_shift(p_staff); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_check := false; END;
  PERFORM pg_temp.act('', NULL);
  RETURN CASE WHEN v_ok IS DISTINCT FROM v_check THEN 'DISAGREE' WHEN v_ok THEN 'both allow' ELSE 'both refuse' END;
END $$;

DO $$
DECLARE
  v_admin int := pg_temp.id('admin');
  v_lib int := pg_temp.id('librarian');
  v_off_a text; v_off_l text; v_closed_a text; v_closed_l text; v_open_a text; v_open_l text;
BEGIN
  BEGIN
    -- Closed all day today (the same set-up as check 33), first with the rule off, then on, then open all day.
    UPDATE library_setting SET setting_value = ((extract(isodow FROM now() AT TIME ZONE 'Asia/Manila')::int % 7) + 1)::text WHERE setting_key = 'shift_days';
    UPDATE library_setting SET setting_value = '00:00' WHERE setting_key = 'shift_start';
    UPDATE library_setting SET setting_value = '24:00' WHERE setting_key = 'shift_end';
    v_off_a := pg_temp.shift_agree(v_admin);  v_off_l := pg_temp.shift_agree(v_lib);
    UPDATE security_switch SET is_on = true WHERE switch_name = 'shift';
    v_closed_a := pg_temp.shift_agree(v_admin);  v_closed_l := pg_temp.shift_agree(v_lib);
    UPDATE library_setting SET setting_value = '1,2,3,4,5,6,7' WHERE setting_key = 'shift_days';
    v_open_a := pg_temp.shift_agree(v_admin);  v_open_l := pg_temp.shift_agree(v_lib);
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(43, 'fn_check_shift and fn_shift_ok agree when the actor is the staff member: an admin is exempt, a librarian is not, outside the desk hours',
    v_off_a = 'both allow' AND v_off_l = 'both allow' AND v_closed_a = 'both allow' AND v_closed_l = 'both refuse'
      AND v_open_a = 'both allow' AND v_open_l = 'both allow',
    format('rule off: admin %s, librarian %s | closed all day, rule on: admin %s, librarian %s | open all day: admin %s, librarian %s',
           v_off_a, v_off_l, v_closed_a, v_closed_l, v_open_a, v_open_l));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(43, 'fn_check_shift and fn_shift_ok agree when the actor is the staff member: an admin is exempt, a librarian is not, outside the desk hours', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 44. sign-in lock-out: twenty failed tries from one IP address lock the address even for another email (five do not),
--     a success does not clear them (only the 15-minute window does) but still clears the email's own count
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_s int := pg_temp.new_student('t44');
  v_email text := (SELECT email FROM student WHERE student_id = v_s);
  v_s2 int := pg_temp.new_student('t44b');
  v_email2 text := (SELECT email FROM student WHERE student_id = v_s2);
  v_nineteen record; v_twenty record; v_own record; v_email_only record; v_aged record; v_status text; v_rows int;
BEGIN
  -- Nineteen wrong tries from one address, each against another email (someone guessing across accounts; five of them
  -- would lock an email but not the address) ...
  FOR i IN 1..19 LOOP PERFORM fn_record_login('guess' || i || '.' || v_email, '10.44.0.1', 'member', false); END LOOP;
  UPDATE login_attempt SET attempted_at = now() - interval '3 minutes' WHERE ip = '10.44.0.1';
  -- ... then a good sign-in to their own account from the same address, which does not clear the address's count ...
  PERFORM fn_record_login(v_email, '10.44.0.1', 'member', true, 'student', v_s);
  UPDATE login_attempt SET attempted_at = now() - interval '2 minutes' WHERE ip = '10.44.0.1' AND success;
  SELECT * INTO v_nineteen FROM fn_login_lookup('someone.' || v_email, '10.44.0.1', 'member');
  -- ... and the 20th wrong try: the address is locked, for every email, the signed-in person's own included.
  PERFORM fn_record_login('guess20.' || v_email, '10.44.0.1', 'member', false);
  SELECT * INTO v_twenty FROM fn_login_lookup('someone.' || v_email, '10.44.0.1', 'member');
  SELECT * INTO v_own FROM fn_login_lookup(v_email, '10.44.0.1', 'member');
  -- A try made while the address is locked is not recorded.
  SELECT status INTO v_status FROM authenticate_user('another.' || v_email, '10.44.0.1', 'member', 'x');
  SELECT count(*) INTO v_rows FROM login_attempt WHERE ip = '10.44.0.1' AND NOT success;

  -- The email's own count is still cleared by that email's success: 3 failures, a success, 2 failures leave 3 tries.
  FOR i IN 1..3 LOOP PERFORM fn_record_login(v_email2, '10.44.0.5', 'member', false); END LOOP;
  UPDATE login_attempt SET attempted_at = now() - interval '5 minutes' WHERE email = v_email2;
  PERFORM fn_record_login(v_email2, '10.44.0.6', 'member', true, 'student', v_s2);
  UPDATE login_attempt SET attempted_at = now() - interval '4 minutes' WHERE email = v_email2 AND success;
  FOR i IN 1..2 LOOP PERFORM fn_record_login(v_email2, '10.44.0.7', 'member', false); END LOOP;
  SELECT * INTO v_email_only FROM fn_login_lookup(v_email2, '10.44.0.8', 'member');

  -- Failures older than the window do not count for an address.
  FOR i IN 1..20 LOOP PERFORM fn_record_login('old' || i || '.' || v_email, '10.44.0.9', 'member', false); END LOOP;
  UPDATE login_attempt SET attempted_at = now() - interval '16 minutes' WHERE ip = '10.44.0.9';
  SELECT * INTO v_aged FROM fn_login_lookup('someone.' || v_email, '10.44.0.9', 'member');

  PERFORM pg_temp.record(44, 'lock-out: twenty failed tries from one IP address lock it even for another email; a success does not clear them (the window does) but still clears the email''s own count',
    NOT v_nineteen.locked AND v_nineteen.tries_left = 1 AND v_twenty.locked AND v_twenty.user_id IS NULL AND v_own.locked
      AND v_status = 'locked' AND v_rows = 20
      AND NOT v_email_only.locked AND v_email_only.tries_left = 3 AND NOT v_aged.locked AND v_aged.tries_left = 5,
    format('19 failures + a success from the address + a check: locked %s, tries left %s (want false, 1) | after the 20th failure: locked %s, own account locked %s, a try made then: %s, failure rows kept at %s (want 20) | '
           'email with 3 failures, a success, 2 failures: locked %s, tries left %s (want 3) | 20 failures older than 15 minutes: locked %s, tries left %s (want 5)',
           v_nineteen.locked, v_nineteen.tries_left, v_twenty.locked, v_own.locked, v_status, v_rows, v_email_only.locked, v_email_only.tries_left, v_aged.locked, v_aged.tries_left));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(44, 'lock-out: twenty failed tries from one IP address lock it even for another email; a success does not clear them (the window does) but still clears the email''s own count', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 45. lock-out: wrong current-password tries (src/auth.php check_password: look up, record a failed try) count and are
--     refused once locked; a try made while locked is not recorded, so it cannot extend the lock
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_s int := pg_temp.new_student('t45');
  v_email text := (SELECT email FROM student WHERE student_id = v_s);
  v_unknown text := 'nobody.t45.' || txid_current() || '@test.example';
  f record; v_refused int := 0; v_recorded int; v_status text; v_locked_calls int := 0;
  v_rows_before int; v_rows_after int; v_max_before timestamptz; v_max_after timestamptz; v_locked record; v_freed record;
BEGIN
  -- check_password for a wrong password: look the account up, and when it is not locked record one failed try.
  FOR i IN 1..7 LOOP
    SELECT * INTO f FROM fn_login_lookup(v_email, '10.45.0.1', 'member');
    IF f.locked THEN v_refused := v_refused + 1;
    ELSE PERFORM fn_record_login(v_email, '10.45.0.1', 'member', false);
    END IF;
  END LOOP;
  SELECT count(*) INTO v_recorded FROM login_attempt WHERE email = v_email AND NOT success;

  -- Sign-ins through authenticate_user: 5 wrong tries lock; the lock then ends 15 minutes after the first of them.
  FOR i IN 1..5 LOOP PERFORM 1 FROM authenticate_user(v_unknown, '10.45.0.2', 'member', 'wrong-' || i); END LOOP;
  UPDATE login_attempt SET attempted_at = now() - interval '14 minutes' WHERE ip = '10.45.0.2';
  SELECT * INTO v_locked FROM fn_login_lookup(v_unknown, '10.45.0.2', 'member');
  SELECT count(*), max(attempted_at) INTO v_rows_before, v_max_before FROM login_attempt WHERE ip = '10.45.0.2';
  FOR i IN 1..3 LOOP
    SELECT status INTO v_status FROM authenticate_user(v_unknown, '10.45.0.2', 'member', 'again-' || i);
    IF v_status = 'locked' THEN v_locked_calls := v_locked_calls + 1; END IF;
  END LOOP;
  SELECT count(*), max(attempted_at) INTO v_rows_after, v_max_after FROM login_attempt WHERE ip = '10.45.0.2';
  -- Two minutes pass: the first try is now older than 15 minutes. Had the refused tries been recorded, it would still be locked.
  UPDATE login_attempt SET attempted_at = attempted_at - interval '2 minutes' WHERE ip = '10.45.0.2';
  SELECT * INTO v_freed FROM fn_login_lookup(v_unknown, '10.45.0.2', 'member');

  PERFORM pg_temp.record(45, 'lock-out: wrong current-password tries are counted and refused once locked; tries made while locked are not recorded and do not extend the lock',
    v_recorded = 5 AND v_refused = 2 AND v_locked.locked AND v_locked_calls = 3
      AND v_rows_before = 5 AND v_rows_after = 5 AND v_max_after = v_max_before AND NOT v_freed.locked,
    format('check_password-style tries: %s recorded (want 5), %s refused (want 2) | authenticate_user: locked %s, then %s of 3 more tries answered locked, failure rows %s -> %s (want 5 -> 5), newest try moved %s | '
           '2 minutes later locked %s (want false)',
           v_recorded, v_refused, v_locked.locked, v_locked_calls, v_rows_before, v_rows_after, v_max_after IS DISTINCT FROM v_max_before, v_freed.locked));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(45, 'lock-out: wrong current-password tries are counted and refused once locked; tries made while locked are not recorded and do not extend the lock', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 46. the last active admin stays (the admin rows are now locked first): demoting, deleting or deactivating the only
--     active admin is refused; another admin can still be demoted or deleted; an inactive admin does not count
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_a int := pg_temp.id('admin');
  v_a_email text := (SELECT email FROM staff WHERE staff_id = pg_temp.id('admin'));
  v_b int; v_b_email text := 't46.admin2.' || txid_current() || '@test.example'; v_l int;
  v_demoted boolean; v_by_demoted text; v_last text; v_self_delete text; v_self_off text; v_inactive_other text;
  v_deleted_admin boolean; v_deleted_lib boolean; v_active_admins int;
BEGIN
  BEGIN
    UPDATE staff SET is_active = false WHERE position = 'admin' AND staff_id <> v_a;     -- leave one active admin
    INSERT INTO staff (first_name, last_name, email, password_hash, position) VALUES ('Test', 'Admin2', v_b_email, '!', 'admin') RETURNING staff_id INTO v_b;
    INSERT INTO staff (first_name, last_name, email, password_hash, position)
    VALUES ('Test', 'Librarian2', 't46.lib.' || txid_current() || '@test.example', '!', 'librarian') RETURNING staff_id INTO v_l;

    PERFORM pg_temp.act('staff', v_a);
    PERFORM fn_update_staff(v_b, 'Test', NULL, 'Admin2', v_b_email, 'librarian', NULL, NULL, v_a);   -- another admin can be demoted
    v_demoted := (SELECT position = 'librarian' FROM staff WHERE staff_id = v_b);
    PERFORM pg_temp.act('staff', v_b);                                                               -- and then cannot demote back
    BEGIN PERFORM fn_update_staff(v_a, 'Test', NULL, 'Admin', v_a_email, 'librarian', NULL, NULL, v_b);
    EXCEPTION WHEN SQLSTATE 'LM004' THEN v_by_demoted := SQLERRM; END;

    PERFORM pg_temp.act('staff', v_a);
    BEGIN PERFORM fn_update_staff(v_a, 'Test', NULL, 'Admin', v_a_email, 'librarian', NULL, NULL, v_a);
    EXCEPTION WHEN SQLSTATE 'LM001' THEN v_last := SQLERRM; END;
    BEGIN PERFORM fn_delete_user('staff', v_a, v_a); EXCEPTION WHEN SQLSTATE 'LM001' THEN v_self_delete := SQLERRM; END;
    BEGIN PERFORM fn_set_user_active('staff', v_a, false, v_a); EXCEPTION WHEN SQLSTATE 'LM001' THEN v_self_off := SQLERRM; END;

    UPDATE staff SET position = 'admin', is_active = false WHERE staff_id = v_b;                     -- an inactive admin does not count
    BEGIN PERFORM fn_update_staff(v_a, 'Test', NULL, 'Admin', v_a_email, 'librarian', NULL, NULL, v_a);
    EXCEPTION WHEN SQLSTATE 'LM001' THEN v_inactive_other := SQLERRM; END;

    UPDATE staff SET is_active = true WHERE staff_id = v_b;                                          -- an active one can be deleted
    PERFORM fn_delete_user('staff', v_b, v_a);
    v_deleted_admin := NOT EXISTS (SELECT 1 FROM staff WHERE staff_id = v_b);
    PERFORM fn_delete_user('staff', v_l, v_a);
    v_deleted_lib := NOT EXISTS (SELECT 1 FROM staff WHERE staff_id = v_l);
    SELECT count(*) INTO v_active_admins FROM staff WHERE position = 'admin' AND is_active;
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(46, 'the last active admin stays: the only admin cannot be demoted, deleted or deactivated, an inactive admin does not count, another admin can still be demoted or deleted',
    v_demoted AND v_by_demoted LIKE '%Only an admin%' AND v_last LIKE '%last active admin%' AND v_self_delete LIKE '%own account%'
      AND v_self_off LIKE '%own account%' AND v_inactive_other LIKE '%last active admin%' AND v_deleted_admin AND v_deleted_lib AND v_active_admins = 1,
    format('another admin demoted %s | the demoted one cannot demote back: %s | the only admin demotes herself: %s | deletes herself: %s | deactivates herself: %s | with only an inactive admin besides: %s | '
           'an active admin deleted %s, a librarian deleted %s | active admins left %s',
           v_demoted, coalesce(v_by_demoted, 'not refused'), coalesce(v_last, 'not refused'), coalesce(v_self_delete, 'not refused'),
           coalesce(v_self_off, 'not refused'), coalesce(v_inactive_other, 'not refused'), v_deleted_admin, v_deleted_lib, v_active_admins));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(46, 'the last active admin stays: the only admin cannot be demoted, deleted or deactivated, an inactive admin does not count, another admin can still be demoted or deleted', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- Checks 47-51: the five known defects fixed after the review (database-only deletes, pgAdmin with no actor, one email
-- across the three tables, the admin lock order, fn_check_shift for the system)
-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- 47. the three database-only deletes: the site's role cannot run them (fn_delete_user still works for it); a superuser and
--     lms_owner still can with an admin staff id, and the routine still refuses a librarian id
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_admin int := pg_temp.id('admin');
  v_s1 int := pg_temp.new_student('t47a');
  v_s2 int := pg_temp.new_student('t47b');
  v_s3 int := pg_temp.new_student('t47c');   -- no history: fn_delete_user may remove it
  v_free int := pg_temp.new_book('t47free', 3, 100);
  v_b1 int := pg_temp.new_book('t47a', 3, 100);
  v_b2 int := pg_temp.new_book('t47b', 3, 100);
  v_x int; v_xf int; v_fine int;
  v_priv boolean; v_priv_user boolean;
  v_app_loan text := 'allowed'; v_app_fine text := 'allowed'; v_app_book text := 'allowed'; v_app_user text := 'failed';
  v_kept boolean; v_lib_refused int := 0; v_loan_gone boolean; v_fine_gone boolean; v_book_gone boolean;
BEGIN
  BEGIN
    v_x := pg_temp.issue(v_s1, NULL, v_b1, v_lib);
    v_xf := pg_temp.issue(v_s2, NULL, v_b2, v_lib);
    v_fine := fn_create_fine(v_xf, 'damaged', 30, v_lib);
    v_priv := has_function_privilege('lms_app', 'fn_delete_book(int, int)', 'EXECUTE')
           OR has_function_privilege('lms_app', 'fn_delete_fine(int, int)', 'EXECUTE')
           OR has_function_privilege('lms_app', 'delete_wrong_transaction(int, int)', 'EXECUTE');
    v_priv_user := has_function_privilege('lms_app', 'fn_delete_user(text, int, int)', 'EXECUTE');

    -- The site's role (signed in as the admin) gets a permission error on each, and the rows stay.
    SET LOCAL ROLE lms_app;
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_admin::text, true);
    BEGIN CALL delete_wrong_transaction(v_x, v_admin); EXCEPTION WHEN insufficient_privilege THEN v_app_loan := 'refused'; END;
    BEGIN PERFORM fn_delete_fine(v_fine, v_admin); EXCEPTION WHEN insufficient_privilege THEN v_app_fine := 'refused'; END;
    BEGIN PERFORM fn_delete_book(v_free, v_admin); EXCEPTION WHEN insufficient_privilege THEN v_app_book := 'refused'; END;
    PERFORM fn_delete_user('student', v_s3, v_admin);   -- Manage Users still works for the site
    v_app_user := 'worked';
    RESET ROLE;
    PERFORM pg_temp.act('', NULL);
    v_kept := EXISTS (SELECT 1 FROM transaction WHERE transaction_id = v_x) AND EXISTS (SELECT 1 FROM fine WHERE fine_id = v_fine)
              AND EXISTS (SELECT 1 FROM book WHERE book_id = v_free) AND NOT EXISTS (SELECT 1 FROM student WHERE student_id = v_s3);

    -- Still refused by the routine itself for a librarian id (here as the superuser, nobody acting).
    BEGIN CALL delete_wrong_transaction(v_x, v_lib); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_lib_refused := v_lib_refused + 1; END;
    BEGIN PERFORM fn_delete_fine(v_fine, v_lib); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_lib_refused := v_lib_refused + 1; END;
    BEGIN PERFORM fn_delete_book(v_free, v_lib); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_lib_refused := v_lib_refused + 1; END;

    -- The superuser (pgAdmin) deletes the loan; lms_owner deletes the fine and the book.
    CALL delete_wrong_transaction(v_x, v_admin);
    SET LOCAL ROLE lms_owner;
    PERFORM fn_delete_fine(v_fine, v_admin);
    PERFORM fn_delete_book(v_free, v_admin);
    RESET ROLE;
    v_loan_gone := NOT EXISTS (SELECT 1 FROM transaction WHERE transaction_id = v_x);
    v_fine_gone := NOT EXISTS (SELECT 1 FROM fine WHERE fine_id = v_fine);
    v_book_gone := NOT EXISTS (SELECT 1 FROM book WHERE book_id = v_free);
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(47, 'the three database-only deletes: lms_app gets a permission error (fn_delete_user still works for it); a superuser and lms_owner still run them with an admin id; a librarian id is still refused',
    NOT v_priv AND v_priv_user AND v_app_loan = 'refused' AND v_app_fine = 'refused' AND v_app_book = 'refused' AND v_app_user = 'worked'
      AND v_kept AND v_lib_refused = 3 AND v_loan_gone AND v_fine_gone AND v_book_gone,
    format('lms_app holds EXECUTE on any of the three: %s (want false), on fn_delete_user: %s | as lms_app: delete_wrong_transaction %s, fn_delete_fine %s, fn_delete_book %s, fn_delete_user %s, nothing deleted %s | '
           'librarian id refused by the routine %s of 3 | superuser deleted the loan %s, lms_owner deleted the fine %s and the book %s',
           v_priv, v_priv_user, v_app_loan, v_app_fine, v_app_book, v_app_user, v_kept, v_lib_refused, v_loan_gone, v_fine_gone, v_book_gone));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(47, 'the three database-only deletes: lms_app gets a permission error (fn_delete_user still works for it); a superuser and lms_owner still run them with an admin id; a librarian id is still refused', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 48. no actor (pgAdmin), row level security ON and the desk OPEN (shift rule on, hours set to all day, as in check 33):
--     fn_issue_book, borrow_book, return_book, fn_create_fine, fn_pay_fine and fn_waive_fine all work given a
--     staff id, the audit rows name the staff member and the settings are put back; a student actor is still refused
-- ---------------------------------------------------------------------------
CREATE FUNCTION pg_temp.audited(p_table text, p_id int, p_action text, p_staff int) RETURNS boolean LANGUAGE sql AS $$
  SELECT EXISTS (SELECT 1 FROM lms.audit_logs WHERE table_name = p_table AND record_id = p_id::text AND action = p_action
                   AND actor_type = 'staff' AND actor_id = p_staff)
$$;

DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_admin int := pg_temp.id('admin');
  v_s_req int := pg_temp.new_student('t48r');
  v_s_ret int := pg_temp.new_student('t48t');
  v_s_fine int := pg_temp.new_student('t48f');
  v_s_dir int := pg_temp.new_student('t48d');
  v_b_req int := pg_temp.new_book('t48req', 3, 100);
  v_b_ret int := pg_temp.new_book('t48ret', 3, 100);
  v_b_fine int := pg_temp.new_book('t48fine', 3, 100);
  v_b_dir int := pg_temp.new_book('t48dir', 3, 100);
  v_req int; v_x_ret int; v_x_fine int; v_fp int; v_fw int;
  v_direct int; v_issued int; v_ret_fine int; v_new_fine int;
  v_on boolean; v_open boolean; v_back boolean := true; v_refused int := 0; v_still_student boolean;
  v_direct_ok boolean; v_issue_ok boolean; v_return_ok boolean; v_create_ok boolean; v_pay_ok boolean; v_waive_ok boolean;
BEGIN
  BEGIN
    -- Fixtures first, while nothing is switched on.
    v_req := fn_create_request(v_s_req, NULL, v_b_req);
    PERFORM fn_approve_request(v_req, v_lib, current_date + 1, '09:00', 'Ready', 'Your book is ready for pickup.');
    v_x_ret := pg_temp.issue(v_s_ret, NULL, v_b_ret, v_lib);
    v_x_fine := pg_temp.issue(v_s_fine, NULL, v_b_fine, v_lib);
    v_fp := fn_create_fine(v_x_fine, 'damaged', 20, v_lib);
    v_fw := fn_create_fine(v_x_fine, 'damaged', 25, v_lib);

    -- Both switches on, the desk open all day (so the librarian id is really checked against the desk hours).
    UPDATE library_setting SET setting_value = '1,2,3,4,5,6,7' WHERE setting_key = 'shift_days';
    UPDATE library_setting SET setting_value = '00:00' WHERE setting_key = 'shift_start';
    UPDATE library_setting SET setting_value = '24:00' WHERE setting_key = 'shift_end';
    UPDATE security_switch SET is_on = true WHERE switch_name IN ('rls', 'shift');
    v_on := fn_switch_on('rls') AND fn_switch_on('shift');
    v_open := fn_within_shift();
    PERFORM pg_temp.act('', NULL);

    v_direct := pg_temp.issue(v_s_dir, NULL, v_b_dir, v_lib);
    v_back := v_back AND pg_temp.no_actor();
    v_issued := fn_issue_book(v_req, v_lib);
    v_back := v_back AND pg_temp.no_actor();
    v_ret_fine := pg_temp.give_back(v_x_ret, v_lib, 'damaged', 25);
    v_back := v_back AND pg_temp.no_actor();
    v_new_fine := fn_create_fine(v_x_fine, 'damaged', 30, v_lib);
    v_back := v_back AND pg_temp.no_actor();
    PERFORM fn_pay_fine(v_fp, v_lib);
    v_back := v_back AND pg_temp.no_actor();
    PERFORM fn_waive_fine(v_fw, v_admin, 'test');
    v_back := v_back AND pg_temp.no_actor();

    v_direct_ok := (SELECT status = 'borrowed' AND staff_id = v_lib FROM transaction WHERE transaction_id = v_direct)
                   AND pg_temp.audited('transaction', v_direct, 'insert', v_lib);
    v_issue_ok := (SELECT status = 'borrowed' AND request_id = v_req FROM transaction WHERE transaction_id = v_issued)
                  AND (SELECT status = 'fulfilled' FROM book_request WHERE request_id = v_req)
                  AND pg_temp.audited('transaction', v_issued, 'insert', v_lib);
    v_return_ok := (SELECT status = 'returned' FROM transaction WHERE transaction_id = v_x_ret) AND v_ret_fine IS NOT NULL
                   AND pg_temp.audited('transaction', v_x_ret, 'update', v_lib) AND pg_temp.audited('fine', v_ret_fine, 'insert', v_lib);
    v_create_ok := (SELECT amount = 30 FROM fine WHERE fine_id = v_new_fine) AND pg_temp.audited('fine', v_new_fine, 'insert', v_lib);
    v_pay_ok := (SELECT status = 'paid' FROM fine WHERE fine_id = v_fp) AND pg_temp.audited('fine', v_fp, 'update', v_lib);
    v_waive_ok := (SELECT status = 'waived' FROM fine WHERE fine_id = v_fw) AND pg_temp.audited('fine', v_fw, 'update', v_admin);

    -- A student who passes a staff id is refused by all six, and stays the acting student (not turned into the staff member).
    PERFORM pg_temp.act('student', v_s_ret);
    BEGIN PERFORM pg_temp.issue(v_s_dir, NULL, v_b_dir, v_lib); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_refused := v_refused + 1; END;
    BEGIN PERFORM fn_issue_book(v_req, v_lib); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_refused := v_refused + 1; END;
    BEGIN PERFORM pg_temp.give_back(v_x_ret, v_lib, 'good'); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_refused := v_refused + 1; END;
    BEGIN PERFORM fn_create_fine(v_x_fine, 'damaged', 5, v_lib); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_refused := v_refused + 1; END;
    BEGIN PERFORM fn_pay_fine(v_fp, v_lib); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_refused := v_refused + 1; END;
    BEGIN PERFORM fn_waive_fine(v_fw, v_admin, 'test'); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_refused := v_refused + 1; END;
    v_still_student := fn_actor_type() = 'student' AND fn_actor_id() = v_s_ret;
    PERFORM pg_temp.act('', NULL);
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(48, 'no actor (pgAdmin), RLS on and the desk open: fn_issue_book, borrow_book, return_book, fn_create_fine, fn_pay_fine and fn_waive_fine work, audit the staff member and put the settings back; a student actor is refused',
    v_on AND v_open AND v_direct_ok AND v_issue_ok AND v_return_ok AND v_create_ok AND v_pay_ok AND v_waive_ok AND v_back
      AND v_refused = 6 AND v_still_student,
    format('rls and shift on %s, desk open %s | borrow_book %s, fn_issue_book %s, return_book %s, fn_create_fine %s, fn_pay_fine %s, fn_waive_fine %s (each worked and its audit rows name the staff member) | settings back after every call %s | '
           'a student actor refused by %s of 6, still the student afterwards %s',
           v_on, v_open, v_direct_ok, v_issue_ok, v_return_ok, v_create_ok, v_pay_ok, v_waive_ok, v_back, v_refused, v_still_student));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(48, 'no actor (pgAdmin), RLS on and the desk open: fn_issue_book, borrow_book, return_book, fn_create_fine, fn_pay_fine and fn_waive_fine work, audit the staff member and put the settings back; a student actor is refused', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 49. one email, one account across staff, students and teachers (insert and update, any letter case); the older
--     student / teacher rule still holds; an edit that leaves the email alone is not blocked
-- ---------------------------------------------------------------------------
CREATE FUNCTION pg_temp.try_sql(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN 'allowed';
EXCEPTION WHEN SQLSTATE 'LM001' THEN
  RETURN SQLERRM;
END $$;

DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_staff_email text := (SELECT email FROM staff WHERE staff_id = pg_temp.id('librarian'));
  v_s int := pg_temp.new_student('t49s');
  v_s_email text;
  v_s2 int := pg_temp.new_student('t49s2');
  v_t int; v_t2 int;
  v_t_email text := 't49t.' || txid_current() || '@test.example';
  v_new text := 't49new.' || txid_current() || '@test.example';
  v_new2 text := 't49new2.' || txid_current() || '@test.example';
  v_new3 text := 't49new3.' || txid_current() || '@test.example';
  v_stu text := 'INSERT INTO student (first_name, last_name, course, year_level, email, password_hash) VALUES (''T'', ''A'', ''BSIT'', 1, %L, ''!'')';
  v_tea text := 'INSERT INTO teacher (first_name, last_name, department, email, password_hash) VALUES (''T'', ''A'', ''Testing'', %L, ''!'')';
  v_sta text := 'INSERT INTO staff (first_name, last_name, email, password_hash, position) VALUES (''T'', ''A'', %L, ''!'', ''librarian'')';
  r record; v_msg text; v_bad text := ''; v_n int := 0;
BEGIN
  BEGIN
    INSERT INTO teacher (first_name, last_name, department, email, password_hash) VALUES ('T49', 'Teacher', 'Testing', v_t_email, '!') RETURNING teacher_id INTO v_t;
    INSERT INTO teacher (first_name, last_name, department, email, password_hash) VALUES ('T49', 'Teacher2', 'Testing', v_new2, '!') RETURNING teacher_id INTO v_t2;
    v_s_email := (SELECT email FROM student WHERE student_id = v_s);
    FOR r IN SELECT * FROM (VALUES
      ('student insert with a staff email (upper case)',   'staff member', format(v_stu, upper(v_staff_email))),
      ('teacher insert with a staff email (mixed case)',   'staff member', format(v_tea, initcap(v_staff_email))),
      ('student update to a staff email',                  'staff member', format('UPDATE student SET email = %L WHERE student_id = %s', upper(v_staff_email), v_s2)),
      ('teacher update to a staff email',                  'staff member', format('UPDATE teacher SET email = %L WHERE teacher_id = %s', upper(v_staff_email), v_t2)),
      ('staff insert with a student email (upper case)',   'belongs to a student', format(v_sta, upper(v_s_email))),
      ('staff insert with a teacher email (mixed case)',   'belongs to a teacher', format(v_sta, initcap(v_t_email))),
      ('staff update to a student email',                  'belongs to a student', format('UPDATE staff SET email = %L WHERE staff_id = %s', upper(v_s_email), v_lib)),
      ('staff update to a teacher email',                  'belongs to a teacher', format('UPDATE staff SET email = %L WHERE staff_id = %s', upper(v_t_email), v_lib)),
      ('student insert with a teacher email (still)',      'belongs to a teacher', format(v_stu, upper(v_t_email))),
      ('teacher insert with a student email (still)',      'belongs to a student', format(v_tea, upper(v_s_email))),
      ('student update to a teacher email (still)',        'belongs to a teacher', format('UPDATE student SET email = %L WHERE student_id = %s', upper(v_t_email), v_s2)),
      ('teacher update to a student email (still)',        'belongs to a student', format('UPDATE teacher SET email = %L WHERE teacher_id = %s', upper(v_s_email), v_t2)),
      ('staff update to an unused email',                  'allowed', format('UPDATE staff SET email = %L WHERE staff_id = %s', v_new, v_lib)),
      ('staff insert with an unused email',                'allowed', format(v_sta, v_new3)),
      ('staff update that leaves the email as it is',      'allowed', format('UPDATE staff SET email = email, first_name = ''Same'' WHERE staff_id = %s', v_lib))
    ) AS c(label, expect, sql)
    LOOP
      v_n := v_n + 1;
      v_msg := pg_temp.try_sql(r.sql);
      IF v_msg NOT LIKE '%' || r.expect || '%' THEN v_bad := v_bad || r.label || ' -> ' || v_msg || '; '; END IF;
    END LOOP;

    -- An address that was shared before the rule (made here with the trigger off) can still be edited, as long as the email stays.
    ALTER TABLE staff DISABLE TRIGGER trg_staff_member_email;
    INSERT INTO staff (first_name, last_name, email, password_hash, position) VALUES ('Legacy', 'Twin', v_s_email, '!', 'librarian');
    ALTER TABLE staff ENABLE TRIGGER trg_staff_member_email;
    v_n := v_n + 1;
    v_msg := pg_temp.try_sql(format('UPDATE staff SET email = email, first_name = ''Edited'' WHERE email = %L', v_s_email));
    IF v_msg <> 'allowed' THEN v_bad := v_bad || 'legacy shared address, edit with the same email -> ' || v_msg || '; '; END IF;
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(49, 'one email across staff, students and teachers: a staff email cannot go to a student or teacher and the other way round (insert and update, any letter case); the student / teacher rule still holds',
    v_bad = '' AND v_n = 16,
    format('%s attempts, wrong answers: %s', v_n, coalesce(nullif(v_bad, ''), 'none')));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(49, 'one email across staff, students and teachers: a staff email cannot go to a student or teacher and the other way round (insert and update, any letter case); the student / teacher rule still holds', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 50. fn_set_user_active: still deactivates and reactivates (staff, student); the only active admin cannot deactivate herself;
--     the active admins are locked in id order before the person's row (a deadlock needs two sessions, so the source is checked)
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_a int := pg_temp.id('admin');
  v_l int := pg_temp.id('librarian');
  v_s int := pg_temp.new_student('t50');
  v_b int; v_lib_off boolean; v_lib_on boolean; v_adm_off boolean; v_adm_on boolean; v_stu_off boolean; v_stu_on boolean;
  v_self text; v_by_lib text; v_active_admins int; v_ordered boolean;
BEGIN
  BEGIN
    UPDATE staff SET is_active = false WHERE position = 'admin' AND staff_id <> v_a;     -- leave one active admin
    INSERT INTO staff (first_name, last_name, email, password_hash, position)
    VALUES ('Test', 'Admin50', 't50.admin2.' || txid_current() || '@test.example', '!', 'admin') RETURNING staff_id INTO v_b;

    PERFORM pg_temp.act('staff', v_a);
    PERFORM fn_set_user_active('staff', v_l, false, v_a);
    v_lib_off := NOT (SELECT is_active FROM staff WHERE staff_id = v_l);
    PERFORM fn_set_user_active('staff', v_l, true, v_a);
    v_lib_on := (SELECT is_active FROM staff WHERE staff_id = v_l);
    PERFORM fn_set_user_active('staff', v_b, false, v_a);                                  -- another admin, while two are active
    v_adm_off := NOT (SELECT is_active FROM staff WHERE staff_id = v_b);
    PERFORM fn_set_user_active('staff', v_b, true, v_a);
    v_adm_on := (SELECT is_active FROM staff WHERE staff_id = v_b);
    PERFORM fn_set_user_active('student', v_s, false, v_a);
    v_stu_off := NOT (SELECT is_active FROM student WHERE student_id = v_s);
    PERFORM fn_set_user_active('student', v_s, true, v_a);
    v_stu_on := (SELECT is_active FROM student WHERE student_id = v_s);

    UPDATE staff SET is_active = false WHERE staff_id = v_b;                               -- one active admin again
    BEGIN PERFORM fn_set_user_active('staff', v_a, false, v_a); EXCEPTION WHEN SQLSTATE 'LM001' THEN v_self := SQLERRM; END;
    PERFORM pg_temp.act('staff', v_l);
    BEGIN PERFORM fn_set_user_active('staff', v_a, false, v_l); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_by_lib := SQLERRM; END;
    SELECT count(*) INTO v_active_admins FROM staff WHERE position = 'admin' AND is_active;
    PERFORM pg_temp.act('', NULL);
    v_ordered := (SELECT prosrc LIKE '%s.position = ''admin'' AND s.is_active ORDER BY s.staff_id FOR UPDATE%' FROM pg_proc
                   WHERE oid = 'lms.fn_set_user_active(text, int, boolean, int)'::regprocedure);
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(50, 'fn_set_user_active: deactivates and reactivates staff and students, the only active admin cannot deactivate herself, and the active admins are locked in id order first',
    v_lib_off AND v_lib_on AND v_adm_off AND v_adm_on AND v_stu_off AND v_stu_on
      AND v_self LIKE '%own account%' AND v_by_lib LIKE '%Only an admin%' AND v_active_admins = 1 AND v_ordered,
    format('librarian off %s, on %s | another admin off %s, on %s | student off %s, on %s | the only admin deactivates herself: %s | a librarian tries: %s | active admins left %s | admin rows locked ORDER BY staff_id %s',
           v_lib_off, v_lib_on, v_adm_off, v_adm_on, v_stu_off, v_stu_on, coalesce(v_self, 'not refused'), coalesce(v_by_lib, 'not refused'), v_active_admins, v_ordered));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(50, 'fn_set_user_active: deactivates and reactivates staff and students, the only active admin cannot deactivate herself, and the active admins are locked in id order first', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- 51. fn_check_shift: outside the desk hours the system is let through (as fn_shift_ok does) even with a librarian id;
--     a staff actor and nobody acting are still refused; an admin is still exempt
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_lib int := pg_temp.id('librarian');
  v_admin int := pg_temp.id('admin');
  v_s int := pg_temp.new_student('t51');
  v_b int := pg_temp.new_book('t51', 3, 100);
  v_x int; v_fine int;
  v_sys text := 'refused'; v_staff text := 'passes'; v_nobody text := 'passes'; v_adm text := 'refused'; v_policy boolean;
BEGIN
  BEGIN
    v_x := pg_temp.issue(v_s, NULL, v_b, v_lib);
    -- Closed all day today, rule on (the same set-up as checks 33 and 43).
    UPDATE library_setting SET setting_value = ((extract(isodow FROM now() AT TIME ZONE 'Asia/Manila')::int % 7) + 1)::text WHERE setting_key = 'shift_days';
    UPDATE library_setting SET setting_value = '00:00' WHERE setting_key = 'shift_start';
    UPDATE library_setting SET setting_value = '24:00' WHERE setting_key = 'shift_end';
    UPDATE security_switch SET is_on = true WHERE switch_name = 'shift';

    PERFORM pg_temp.act('system', NULL);
    BEGIN PERFORM fn_check_shift(v_lib); v_sys := 'passes'; EXCEPTION WHEN SQLSTATE 'LM004' THEN v_sys := 'refused'; END;
    v_policy := fn_shift_ok();
    v_fine := fn_create_fine(v_x, 'damaged', 10, v_lib);       -- a real routine, as the system, with a librarian id, desk closed
    PERFORM pg_temp.act('staff', v_lib);
    BEGIN PERFORM fn_check_shift(v_lib); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_staff := 'refused'; END;
    PERFORM pg_temp.act('', NULL);
    BEGIN PERFORM fn_check_shift(v_lib); EXCEPTION WHEN SQLSTATE 'LM004' THEN v_nobody := 'refused'; END;
    PERFORM pg_temp.act('staff', v_admin);
    BEGIN PERFORM fn_check_shift(v_admin); v_adm := 'passes'; EXCEPTION WHEN SQLSTATE 'LM004' THEN v_adm := 'refused'; END;
    PERFORM pg_temp.act('', NULL);
    RAISE EXCEPTION 'undo' USING ERRCODE = 'LM999';
  EXCEPTION WHEN SQLSTATE 'LM999' THEN NULL;
  END;
  PERFORM pg_temp.record(51, 'fn_check_shift: closed desk, the system passes with a librarian id (like fn_shift_ok); a librarian actor and nobody acting are refused; an admin passes',
    v_sys = 'passes' AND v_policy AND v_fine IS NOT NULL AND v_staff = 'refused' AND v_nobody = 'refused' AND v_adm = 'passes',
    format('system actor + librarian id: %s, fn_shift_ok %s, fn_create_fine as the system %s | librarian actor: %s | nobody acting: %s | admin actor: %s',
           v_sys, v_policy, v_fine IS NOT NULL, v_staff, v_nobody, v_adm));
EXCEPTION WHEN others THEN
  PERFORM pg_temp.record(51, 'fn_check_shift: closed desk, the system passes with a librarian id (like fn_shift_ok); a librarian actor and nobody acting are refused; an admin passes', false, SQLERRM);
END $$;

-- ---------------------------------------------------------------------------
-- Results
-- ---------------------------------------------------------------------------
\pset tuples_only on
\pset format unaligned
\echo ''
\echo 'Results'
SELECT CASE WHEN pass THEN 'PASS' ELSE 'FAIL' END || '  ' || lpad(n::text, 2) || '. ' || name
       || CASE WHEN pass THEN '' ELSE E'\n        ' || coalesce(detail, '') END
  FROM t_result ORDER BY n;
SELECT format('%s of %s checks passed', count(*) FILTER (WHERE pass), count(*)) FROM t_result;
\echo ''
\echo 'Who did what during the tests (audit_logs, grouped):'
SELECT format('  %-7s %-4s %-6s %-15s %s row(s)', a.actor_type, coalesce(a.actor_id::text, '-'), a.action, a.table_name, count(*))
  FROM audit_logs a, t_meta m
 WHERE a.audit_id > m.audit_from
 GROUP BY a.actor_type, a.actor_id, a.action, a.table_name
 ORDER BY a.actor_type, a.actor_id NULLS FIRST, a.table_name, a.action;
\pset tuples_only off
\pset format aligned

-- Make the run fail (non-zero exit code) when any check failed.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM t_result WHERE NOT pass) THEN
    RAISE EXCEPTION 'Some checks failed. Fix the routine, not the test.';
  END IF;
END $$;
