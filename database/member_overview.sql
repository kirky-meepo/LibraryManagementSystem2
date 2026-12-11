-- member_overview.sql: who owns which table and which routines (PC318 Group 7). Read only: nothing is changed.
-- Run it in pgAdmin on the database lms2 (Query Tool, F5), or:  psql -U postgres -d lms2 -f database/member_overview.sql
-- Query 1 lists every routine each member owns, with its table, its operation and its arguments.
-- Query 2 lists the columns of each member's table.
-- Query 3 shows the source of one routine (change the name in the WHERE line).

SET search_path = lms, public;

-- Query 1: member -> table -> operation -> routine (a missing routine would show an empty kind)
WITH m(rank, member, tbl, op, routine) AS (VALUES
  (1, 'Surban',   'book',        'Create', 'fn_create_book'),
  (1, 'Surban',   'book',        'Read',   'fn_list_books'),
  (1, 'Surban',   'book',        'Read',   'fn_get_book'),
  (1, 'Surban',   'book',        'Read',   'fn_list_categories'),
  (1, 'Surban',   'book',        'Update', 'fn_update_book_details'),
  (1, 'Surban',   'book',        'Delete', 'fn_delete_book'),
  (1, 'Surban',   'book',        'Helper', 'fn_isbn_normalize'),
  (1, 'Surban',   'book',        'Helper', 'fn_tidy_category'),
  (1, 'Surban',   'book',        'Helper', 'fn_check_book'),
  (2, 'Abalde',   'student',     'Create', 'fn_create_student'),
  (2, 'Abalde',   'student',     'Read',   'fn_list_students'),
  (2, 'Abalde',   'student',     'Read',   'fn_get_student'),
  (2, 'Abalde',   'student',     'Read',   'fn_list_courses'),
  (2, 'Abalde',   'student',     'Update', 'fn_update_student'),
  (2, 'Abalde',   'teacher',     'Create', 'fn_create_teacher'),
  (2, 'Abalde',   'teacher',     'Read',   'fn_list_teachers'),
  (2, 'Abalde',   'teacher',     'Read',   'fn_get_teacher'),
  (2, 'Abalde',   'teacher',     'Read',   'fn_list_departments'),
  (2, 'Abalde',   'teacher',     'Update', 'fn_update_teacher'),
  (2, 'Abalde',   'student, teacher', 'Delete', 'fn_delete_user'),
  (3, 'Cafino',   'staff',       'Create', 'fn_create_staff'),
  (3, 'Cafino',   'staff',       'Read',   'fn_list_staff'),
  (3, 'Cafino',   'staff',       'Read',   'fn_get_staff'),
  (3, 'Cafino',   'staff',       'Update', 'fn_update_staff'),
  (3, 'Cafino',   'staff',       'Update', 'fn_update_my_profile'),
  (3, 'Cafino',   'staff',       'Delete', 'fn_delete_user'),
  (4, 'Pugnaria', 'transaction', 'Create', 'borrow_book'),
  (4, 'Pugnaria', 'transaction', 'Read',   'view_transactions'),
  (4, 'Pugnaria', 'transaction', 'Read',   'fn_get_transaction'),
  (4, 'Pugnaria', 'transaction', 'Update', 'return_book'),
  (4, 'Pugnaria', 'transaction', 'Update', 'mark_overdue_transactions'),
  (4, 'Pugnaria', 'transaction', 'Delete', 'delete_wrong_transaction'),
  (5, 'Jaramel',  'fine',        'Create', 'fn_create_fine'),
  (5, 'Jaramel',  'fine',        'Read',   'fn_list_fines'),
  (5, 'Jaramel',  'fine',        'Read',   'fn_get_fine'),
  (5, 'Jaramel',  'fine',        'Update', 'fn_pay_fine'),
  (5, 'Jaramel',  'fine',        'Update', 'fn_waive_fine'),
  (5, 'Jaramel',  'fine',        'Delete', 'fn_delete_fine')
)
SELECT m.member, m.tbl AS "table", m.op AS operation, m.routine,
       CASE p.prokind WHEN 'p' THEN 'procedure' WHEN 'f' THEN 'function' END AS kind,
       pg_get_function_arguments(p.oid) AS arguments
  FROM m
  LEFT JOIN pg_proc p ON p.proname = m.routine AND p.pronamespace = 'lms'::regnamespace
 ORDER BY m.rank, m.tbl, CASE m.op WHEN 'Create' THEN 1 WHEN 'Read' THEN 2 WHEN 'Update' THEN 3 WHEN 'Delete' THEN 4 ELSE 5 END, m.routine;

-- Query 2: the columns of each member's table
SELECT c.table_name AS "table", c.ordinal_position AS no, c.column_name, c.data_type, c.is_nullable AS nullable
  FROM information_schema.columns c
 WHERE c.table_schema = 'lms' AND c.table_name IN ('book', 'student', 'teacher', 'staff', 'transaction', 'fine')
 ORDER BY array_position(ARRAY['book', 'student', 'teacher', 'staff', 'transaction', 'fine'], c.table_name::text), c.ordinal_position;

-- Query 3: the source of one routine (change the name)
SELECT p.proname AS routine, pg_get_function_arguments(p.oid) AS arguments, p.prosrc AS body
  FROM pg_proc p
 WHERE p.pronamespace = 'lms'::regnamespace AND p.proname = 'fn_create_book';
