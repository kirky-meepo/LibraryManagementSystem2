-- 04c_2_book_surban.sql: BOOK, owned by Rochie Ann B. Surban (PC318 Group 7). Table: book.
--   Create  fn_create_book           Add New Book            public/librarian/book_add.php:22
--   Read    fn_list_books            Manage Books            public/librarian/books.php:41
--                                    Catalog (members)       public/member/catalog.php:40
--           fn_get_book              Edit pop-up, filters    public/api/book_save.php:18, public/librarian/requests.php:23,
--                                    book titles in messages public/librarian/books.php:19, public/member/catalog.php:20
--           fn_list_categories       category lists          src/books.php:48
--   Update  fn_update_book_details   Edit book pop-up        public/api/book_save.php:43
--   Delete  fn_delete_book           database only (admin); a book with requests or loans is archived instead.
--                                    The site's role lms_app cannot run it (05_roles.sql); a superuser or lms_owner can, for example in pgAdmin.
-- Checks it uses: fn_isbn_normalize, fn_tidy_category, fn_check_book (below), fn_like and paging (04c_1_helpers.sql).
-- Read only, to try in pgAdmin:   SELECT * FROM lms.fn_list_books(NULL, NULL, false, false, 10, 0);
-- How it runs: reset.ps1 loads every database/0*.sql in file-name order (this one after 04b_auth.sql, before 04d_security.sql).
-- In pgAdmin, connected to the built database, the whole file can be run again: it only uses CREATE OR REPLACE.
-- Path of every call: page (button) -> PHP file -> one prepared statement inside tx() (src/auth.php, db_tx() in src/db.php sets
-- app.actor_type and app.actor_id) -> the routine below -> the table and a row in audit_logs. Line numbers are from this build.

SET search_path = lms, public;
SET client_min_messages = warning;

-- ISBN-10 or ISBN-13 (hyphens and spaces allowed) as ISBN-13 written 978-XXXXXXXXXX, or NULL when the check digit
-- is wrong. The same rule as isbn_normalize() in src/books.php, so a title can never be added twice under two forms.
CREATE OR REPLACE FUNCTION fn_isbn_normalize(p_raw text) RETURNS text
LANGUAGE plpgsql IMMUTABLE SET search_path = lms, pg_temp AS $$
DECLARE
  d text := upper(regexp_replace(coalesce(p_raw, ''), '[\s-]+', '', 'g'));
  s int := 0;
BEGIN
  IF d ~ '^\d{9}[\dX]$' THEN
    FOR i IN 1..10 LOOP
      s := s + (CASE WHEN substr(d, i, 1) = 'X' THEN 10 ELSE substr(d, i, 1)::int END) * (11 - i);
    END LOOP;
    IF s % 11 <> 0 THEN RETURN NULL; END IF;
    d := '978' || left(d, 9);
    s := 0;
    FOR i IN 1..12 LOOP
      s := s + substr(d, i, 1)::int * (CASE WHEN i % 2 = 0 THEN 3 ELSE 1 END);
    END LOOP;
    d := d || ((10 - s % 10) % 10)::text;
  END IF;
  IF d !~ '^97[89]\d{10}$' THEN RETURN NULL; END IF;
  s := 0;
  FOR i IN 1..13 LOOP
    s := s + substr(d, i, 1)::int * (CASE WHEN i % 2 = 0 THEN 3 ELSE 1 END);
  END LOOP;
  IF s % 10 <> 0 THEN RETURN NULL; END IF;
  RETURN left(d, 3) || '-' || substr(d, 4);
END $$;

-- Category tidy-up: trimmed, inner spaces collapsed, and the spelling of an existing category when only the
-- letter case differs ("software engineering" joins "Software Engineering"). The book being edited does not count,
-- so fixing the letter case of a category only that book uses still works.
CREATE OR REPLACE FUNCTION fn_tidy_category(p_category text, p_except_book_id int DEFAULT NULL) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT coalesce((SELECT b.category::text FROM book b
                    WHERE lower(b.category) = lower(x.c) AND b.book_id IS DISTINCT FROM p_except_book_id
                    ORDER BY b.book_id LIMIT 1), x.c)
    FROM (SELECT regexp_replace(btrim(coalesce(p_category, '')), '\s+', ' ', 'g') AS c) x
$$;

-- Title, author, category and cost rules shared by create and edit. Returns the ISBN in its stored form.
CREATE OR REPLACE FUNCTION fn_check_book(p_isbn text, p_title text, p_author text, p_category text, p_cost numeric, p_except_id int)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE v_isbn text; v_dupe text;
BEGIN
  IF nullif(btrim(coalesce(p_isbn, '')), '') IS NOT NULL THEN
    v_isbn := fn_isbn_normalize(p_isbn);
    IF v_isbn IS NULL THEN
      PERFORM fn_rule('This is not a valid ISBN. Type the 10 or 13 digits from the back cover; hyphens are fine.');
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('isbn:' || v_isbn));
    SELECT b.title INTO v_dupe FROM book b
     WHERE replace(b.isbn, '-', '') = replace(v_isbn, '-', '') AND b.book_id IS DISTINCT FROM p_except_id;
    IF v_dupe IS NOT NULL THEN
      PERFORM fn_rule(format('A book with this ISBN already exists: %s. Edit that book instead of adding it again.', v_dupe));
    END IF;
  END IF;
  IF coalesce(btrim(p_title), '') = '' THEN PERFORM fn_rule('Type the title.'); END IF;
  IF char_length(btrim(p_title)) > 200 THEN PERFORM fn_rule('The title can be at most 200 characters.'); END IF;
  IF coalesce(btrim(p_author), '') = '' THEN PERFORM fn_rule('Type the author.'); END IF;
  IF char_length(btrim(p_author)) > 150 THEN PERFORM fn_rule('The author can be at most 150 characters.'); END IF;
  IF coalesce(btrim(p_category), '') = '' THEN PERFORM fn_rule('Pick a category from the list or type a new one.'); END IF;
  IF char_length(btrim(p_category)) > 60 THEN PERFORM fn_rule('The category can be at most 60 characters.'); END IF;
  IF p_cost IS NULL OR p_cost < 0 OR p_cost > 99999999.99 THEN
    PERFORM fn_rule('Replacement cost must be 0 or more pesos, for example 2450 or 2450.50.');
  END IF;
  RETURN v_isbn;
END $$;

-- Add New Book. Every copy goes on the shelf (trg_book_new_copies). A new title may have up to 5 copies
-- (the copy_limit default); only an admin raises a title's limit afterwards (fn_set_copy_limit).
CREATE OR REPLACE FUNCTION fn_create_book(p_isbn text, p_title text, p_author text, p_category text, p_copies_total int,
                                          p_replacement_cost numeric, p_staff_id int)
RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  c_default_limit constant int := 5;   -- the DEFAULT of book.copy_limit in 01_schema.sql
  v_category text := fn_tidy_category(p_category);
  v_isbn text;
  v_id int;
BEGIN
  PERFORM fn_check_staff(p_staff_id);
  v_isbn := fn_check_book(p_isbn, p_title, p_author, v_category, p_replacement_cost, NULL);
  IF p_copies_total IS NULL OR p_copies_total < 1 OR p_copies_total > c_default_limit THEN
    PERFORM fn_rule(format('Copies must be a whole number from 1 to %s. An admin can raise the limit for a title.', c_default_limit));
  END IF;
  INSERT INTO book (isbn, title, author, category, copies_total, copies_available, replacement_cost, added_by_id)
  VALUES (v_isbn, btrim(p_title), btrim(p_author), v_category, p_copies_total, p_copies_total, round(p_replacement_cost, 2), p_staff_id)
  RETURNING book_id INTO v_id;
  RETURN v_id;
END $$;

-- Edit book: catalogue details only. Copies go through fn_set_copies_total, the limit through fn_set_copy_limit.
CREATE OR REPLACE FUNCTION fn_update_book_details(p_book_id int, p_isbn text, p_title text, p_author text, p_category text,
                                                  p_replacement_cost numeric, p_staff_id int)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE v_category text := fn_tidy_category(p_category, p_book_id); v_isbn text;
BEGIN
  PERFORM fn_check_staff(p_staff_id);
  PERFORM 1 FROM book b WHERE b.book_id = p_book_id FOR UPDATE;
  IF NOT FOUND THEN PERFORM fn_rule('That book no longer exists. Reload the page.', 'LM002'); END IF;
  v_isbn := fn_check_book(p_isbn, p_title, p_author, v_category, p_replacement_cost, p_book_id);
  UPDATE book b
     SET isbn = v_isbn, title = btrim(p_title), author = btrim(p_author), category = v_category,
         replacement_cost = round(p_replacement_cost, 2)
   WHERE b.book_id = p_book_id;
END $$;

-- Manage Books and the member Catalog. Archived titles only when asked; "only available" means a copy on the shelf.
CREATE OR REPLACE FUNCTION fn_list_books(p_search text DEFAULT NULL, p_category text DEFAULT NULL,
                                         p_only_available boolean DEFAULT false, p_include_archived boolean DEFAULT false,
                                         p_limit int DEFAULT 25, p_offset int DEFAULT 0)
RETURNS TABLE (book_id int, isbn text, title text, author text, category text, copies_total int, copies_available int,
               replacement_cost numeric, added_by_id int, date_added date, is_archived boolean, added_by_name text,
               on_loan int, total_loans int, reserved int, pending_requests int, total_requests int, availability text,
               copy_limit int, total_count bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT v.book_id, v.isbn::text, v.title::text, v.author::text, v.category::text, v.copies_total, v.copies_available,
         v.replacement_cost::numeric, v.added_by_id, v.date_added, v.is_archived, v.added_by_name::text,
         v.on_loan, v.total_loans, v.reserved, v.pending_requests, v.total_requests, v.availability::text, v.copy_limit,
         count(*) OVER ()
    FROM v_book_detail v
   WHERE (coalesce(p_include_archived, false) OR NOT v.is_archived)
     AND (NOT coalesce(p_only_available, false) OR v.copies_available > 0)
     AND (coalesce(p_category, '') = '' OR v.category = p_category)
     AND (coalesce(btrim(p_search), '') = ''
          OR v.title ILIKE fn_like(btrim(p_search)) OR v.author ILIKE fn_like(btrim(p_search))
          OR replace(coalesce(v.isbn, ''), '-', '') ILIKE fn_like(replace(btrim(p_search), '-', '')))
   ORDER BY v.is_archived, v.title, v.book_id
   LIMIT fn_page_limit(p_limit) OFFSET fn_page_offset(p_offset)
$$;

-- One book with its counts, or no row.
CREATE OR REPLACE FUNCTION fn_get_book(p_book_id int)
RETURNS TABLE (book_id int, isbn text, title text, author text, category text, copies_total int, copies_available int,
               replacement_cost numeric, added_by_id int, date_added date, is_archived boolean, added_by_name text,
               on_loan int, total_loans int, reserved int, pending_requests int, total_requests int, availability text,
               copy_limit int)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT v.book_id, v.isbn::text, v.title::text, v.author::text, v.category::text, v.copies_total, v.copies_available,
         v.replacement_cost::numeric, v.added_by_id, v.date_added, v.is_archived, v.added_by_name::text,
         v.on_loan, v.total_loans, v.reserved, v.pending_requests, v.total_requests, v.availability::text, v.copy_limit
    FROM v_book_detail v WHERE v.book_id = p_book_id
$$;

-- Categories in use, for the filters and the Add New Book suggestions (members never see archived-only ones).
CREATE OR REPLACE FUNCTION fn_list_categories(p_include_archived boolean DEFAULT true)
RETURNS TABLE (category text, titles bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = lms, pg_temp AS $$
  SELECT b.category::text, count(*) FROM book b
   WHERE coalesce(p_include_archived, true) OR NOT b.is_archived
   GROUP BY b.category ORDER BY b.category
$$;

-- ---------------------------------------------------------------------------
-- Delete (admin only, nothing in the history)
-- ---------------------------------------------------------------------------

-- fn_delete_book: a title that was added by mistake. Refused as soon as it has a request or a loan: archive it instead.
CREATE OR REPLACE FUNCTION fn_delete_book(p_book_id int, p_staff_id int DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = lms, pg_temp AS $$
DECLARE
  v_staff int := fn_acting_staff(p_staff_id);
  v_title text;
  v_type  text := coalesce(current_setting('app.actor_type', true), '');
  v_id    text := coalesce(current_setting('app.actor_id', true), '');
BEGIN
  -- Nobody signed in (pgAdmin): act as this staff member from the start, before the first read, or row level security
  -- hides the book's requests and loans from this routine and the history check below would see none.
  -- The settings are put back at the end.
  IF v_type = '' THEN
    PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_staff::text, true);
  END IF;
  PERFORM fn_check_staff(v_staff, true);
  SELECT b.title INTO v_title FROM book b WHERE b.book_id = p_book_id FOR UPDATE;
  IF v_title IS NULL THEN
    PERFORM fn_rule('That book does not exist.', 'LM002');
  END IF;
  IF EXISTS (SELECT 1 FROM book_request r WHERE r.book_id = p_book_id) OR EXISTS (SELECT 1 FROM transaction x WHERE x.book_id = p_book_id) THEN
    PERFORM fn_rule(format('“%s” has requests or loans, so it cannot be deleted. Archive it instead.', v_title));
  END IF;
  PERFORM set_config('app.actor_type', 'staff', true), set_config('app.actor_id', v_staff::text, true);
  DELETE FROM book WHERE book_id = p_book_id;
  PERFORM set_config('app.actor_type', v_type, true), set_config('app.actor_id', v_id, true);
END $$;
