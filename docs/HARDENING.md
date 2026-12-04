# Database hardening

How the LibraryInventorySystem follows the five layers and the patch-management note from the Group 7 hardening presentation. Each layer says what this project does, the exact lines to change on Windows, and how to check it.

The server here is PostgreSQL 18 on Windows, installed in `C:\Program Files\PostgreSQL\18`. Its configuration files are in the data directory:

- `C:\Program Files\PostgreSQL\18\data\postgresql.conf`
- `C:\Program Files\PostgreSQL\18\data\pg_hba.conf`

The project scripts never edit these files. Make the changes yourself: open Notepad **as administrator**, edit the file, save it, then restart or reload as noted. Take a copy of each file first.

## What was found on this PC (Nov 20, 2026)

| Setting | Found | Target |
| --- | --- | --- |
| listen_addresses | `*` (every network card) | `localhost` |
| port | 5432 | 5432 |
| pg_hba.conf rules | all `scram-sha-256`, no `trust` | keep |
| password_encryption | scram-sha-256 | keep |
| log_connections / log_disconnections | off | on |
| log_statement | none | ddl |
| logging_collector | on | keep |
| Extensions in the lms2 database | plpgsql only | keep |
| Login roles | postgres (superuser), lms_app | keep; the site uses only lms_app |

## Layer 1: Network

**What it does here.** The site and PostgreSQL run on the same PC, so the database should not accept connections from any other machine.

**Change** in `postgresql.conf` (search for each name and replace the line):

```conf
listen_addresses = 'localhost'      # was '*'
port = 5432
```

`listen_addresses` needs a restart. In PowerShell **as administrator**:

```powershell
Restart-Service postgresql-x64-18
```

Also check that Windows Firewall has no rule that lets other machines reach port 5432:

```powershell
Get-NetFirewallRule -Enabled True -Direction Inbound | Where-Object DisplayName -like '*Postgre*' | Format-Table DisplayName, Action, Profile
```

If a rule shows Allow, disable it: `Disable-NetFirewallRule -DisplayName "<the name shown>"`.

**Check.** `psql -U postgres -c "SHOW listen_addresses;"` prints `localhost`.

## Layer 2: Authentication

**What it does here.** Every connection needs a password, checked with SCRAM-SHA-256. There is no `trust` rule, so nobody connects without a password, not even from this PC.

This PC already has the right rules. The active lines in `pg_hba.conf` should read:

```conf
# TYPE  DATABASE        USER            ADDRESS                 METHOD
local   all             all                                     scram-sha-256
host    all             all             127.0.0.1/32            scram-sha-256
host    all             all             ::1/128                 scram-sha-256
local   replication     all                                     scram-sha-256
host    replication     all             127.0.0.1/32            scram-sha-256
host    replication     all             ::1/128                 scram-sha-256
```

In `postgresql.conf` make the default explicit:

```conf
password_encryption = scram-sha-256
```

After editing `pg_hba.conf`, reload with `psql -U postgres -c "SELECT pg_reload_conf();"`.

Passwords in this project:

- The `postgres` superuser password lives only in `.env` (PGPASSWORD), which Git ignores. The reset and test scripts use it; the site never does.
- The `lms_app` password is `APP_DB_PASS` in `.env`. `database/05_roles.sql` sets it with statement logging switched off for that one command, so it never reaches the server log.
- Site passwords are hashed with PHP `password_hash` (bcrypt) and checked with `password_verify`. Only the hash ever reaches the database, and the routines refuse any value that is not password_hash() output.
- The sign-in rules live in the database (`database/04b_auth.sql`): `fn_login_lookup` applies the lock-out (5 failed sign-ins in 15 minutes for the same email, or 20 from the same IP address, lock sign-in for 15 minutes) and returns no account data at all while locked; `fn_record_login` writes `login_attempt` and the audit row.
- **Create an account** makes students and teachers only, never staff (`fn_register_member`). One email belongs to one person across students, teachers and staff. At most 5 accounts per IP address per hour.
- **Forgot your password** works for every active account. PHP makes a 32-byte random token; the database stores only its sha256 (`password_reset.token_hash`), so a copy of the database cannot be used to reset anyone. A link works for 30 minutes and only once, and using it kills every other open link of that account. At most 3 open links per account and 5 per IP address per hour. The page gives the same answer for every email, so it cannot be used to find out who has an account. The link is built from `APP_URL`, never from the request's Host header, and the reset page sends `Referrer-Policy: no-referrer` and `Cache-Control: no-store`. After a reset the owner gets a "Your password was changed" email. An email belongs to one account across staff, students and teachers (database triggers, code LM001), so a reset link or a one-time code can never be ambiguous between a staff account and a member account.

**Check.**

```sql
SELECT rolname, left(rolpassword, 14) AS starts_with FROM pg_authid WHERE rolcanlogin;
-- every row starts with SCRAM-SHA-256$
SELECT line_number, type, database, user_name, address, auth_method FROM pg_hba_file_rules;
-- no row says trust
```

## Layer 3: Authorization

**What it does here.** Least privilege with three roles from `database/05_roles.sql`:

| Role | Can log in | What it may do |
| --- | --- | --- |
| lms_owner | No | Owns every table, view and routine in the lms2 database. Only used through the superuser that runs the SQL files. |
| lms_app | Yes (the PHP site) | SELECT on tables and views, but on staff, student and teacher only the columns without `password_hash`. UPDATE only on `library_setting.setting_value`. No INSERT or UPDATE on people or books: every change goes through a routine. EXECUTE on the routines, except `fn_delete_book`, `fn_delete_fine` and `delete_wrong_transaction` (database only: no page calls them, a superuser or `lms_owner` runs them in pgAdmin). No DELETE anywhere, no DDL, not a superuser. |
| lms_report | No (until you enable it) | SELECT on the ten views only. |

Every state change (copies, requests, loans, returns, fines, messages, deactivation, delete) goes through a SECURITY DEFINER routine owned by lms_owner. The app role cannot even update `book.copies_available`, `transaction` or `fine` directly, so a bug in a PHP page cannot break the library rules.

The copy limit is the same idea at column level: lms_app may INSERT into `book` only the columns `isbn, title, author, category, copies_total, copies_available, replacement_cost, added_by_id, date_added`, so a new title always starts with the default limit of 5, and it has no UPDATE on `copy_limit`. Only `fn_set_copy_limit` changes it, and that routine checks the caller is an admin. `ck_book_within_limit` refuses any total above the limit even if a routine has a bug.

`REVOKE ALL ... FROM PUBLIC` is applied to the database, the `public` and `lms` schemas, every table, sequence and routine, and to future routines through default privileges.

To let a reporting tool sign in as lms_report:

```sql
ALTER ROLE lms_report LOGIN PASSWORD 'a-long-random-password';
```

The row level security policies recognise the report role by membership, so a login granted `lms_report` (`GRANT lms_report TO that_login`) reads everything like `lms_report` itself.

The app role cannot read `password_reset` at all, cannot insert into `login_attempt` (only `fn_record_login` does), and cannot run the internal helper `fn_auth_store_hash`: a new hash is stored only through `fn_set_password` (your own account), `fn_staff_reset_password` (the Manage Users rules) or `fn_reset_password` (a valid link).

Since Step 17 the site reads and writes people, books, loans and fines only through the Create and Read functions in `database/04c_*.sql` (one file per member) (and the views), so the app role needs no direct write on those tables at all, and no function except `fn_login_lookup` ever returns a password hash.

**Check.** `database\run_tests.ps1` prints PASS for checks 11 to 13, 18 and 23: the app role cannot change copies, delete loans, deactivate people, create tables, read reset links, store a hash directly, read or write `password_hash`, or insert and update people and books; the report role reads views but not tables; PUBLIC has no access.

## Layer 4: Attack surface

**What it does here.**

- **Extensions.** The lms2 database has only `plpgsql`, which PostgreSQL needs for the routines. No other extension is installed or needed. Check with `\dx` in psql.
- **Sample databases.** The project creates only `lms2` (and `lms2_test` while tests run). Run `\l` in psql, and drop any sample or practice database you no longer need with `DROP DATABASE name;`. Never drop `postgres`, `template0` or `template1`.
- **Default accounts.** The only login roles are `postgres` and `lms_app`. The site never connects as `postgres` or any superuser: `.env` sets `DB_USER=lms_app`. `lms_owner` and `lms_report` cannot log in.
- **Superuser password.** The `postgres` password was reset during setup to a temporary value. Change it to a long private one, then update `PGPASSWORD` in `.env`:

  ```sql
  \password postgres
  ```

  (`\password` sends the password already hashed, so it never appears in any log.)
- **Web side.** Only `public/` is served. `src/`, `database/`, `.env` and `storage/logs/` sit outside the web root.

**Check.** `SELECT rolname, rolsuper FROM pg_roles WHERE rolcanlogin;` shows postgres (superuser) and lms_app (not superuser), nothing else.

## Layer 5: Host files and logging

**Data directory permissions.** The data directory should be readable only by the PostgreSQL service account, SYSTEM and Administrators. Look at it with:

```powershell
icacls "C:\Program Files\PostgreSQL\18\data"
```

If `Users`, `Authenticated Users` or `Everyone` appears, remove it (PowerShell as administrator):

```powershell
icacls "C:\Program Files\PostgreSQL\18\data" /remove:g "Users" "Authenticated Users" "Everyone"
```

**Server logging.** Add or change these lines in `postgresql.conf`:

```conf
logging_collector = on                 # already on here
log_connections = on                   # PostgreSQL 18 reads "on" as receipt,authentication,authorization
log_disconnections = on
log_statement = 'ddl'                  # every CREATE, ALTER, DROP is written to the log
log_line_prefix = '%m [%p] %q%u@%d '   # time, process, user@database
```

These take effect after `psql -U postgres -c "SELECT pg_reload_conf();"`. The logs are written to `C:\Program Files\PostgreSQL\18\data\log\`.

**Our own audit trail.** The `audit_log` table records every insert, update and delete on staff, student, teacher, book, book_request, transaction, fine and library_setting: who did it (staff, student, teacher or system, with the id), what changed (old and new values) and when. Password hashes are never stored, only `password_changed: true`. Admins read it on the Activity page.

Signing in and out, sign-ups and password changes are audited by the routines themselves (`login`, `logout`, `sign_up`, `password_changed`, `password_reset_by_staff`, `password_reset_requested`, `password_reset`). None of these rows holds a password, a hash or a token. `password_reset` has no audit trigger on purpose: it would copy the token hash.

**Site logs.** With `APP_ENV=prod`, the site shows a short error page and writes the details to `storage/logs/` (outside `public/`), never to the browser.

**Email and the API key.**

- `MAIL_DRIVER=outbox` (the default) writes every email, including live reset links, to `storage/outbox/`. That folder is outside `public/`, is not committed (`.gitignore`), and should be emptied after a demo. The Demo mode box on Forgot your password appears only when `APP_ENV=dev` and the outbox driver is on and a link was really made.
- `MAIL_DRIVER=brevo` sends through Brevo over HTTPS with certificate checks on. `BREVO_API_KEY` lives only in `.env` (never committed, never in `.env.example`). If Brevo fails, the log line says only the HTTP status: never the key, the token or the address. The command-line tools never print the key either.
- Use a Brevo key with **Restricted** access (Transactional email only). If a key is ever pasted somewhere public or into a chat, delete it in Brevo and make a new one.

**Server options.** `APP_ENV=prod` makes `seed_passwords.php` refuse an `OFFICE_ADMIN_PASSWORD` shorter than 14 characters. `SESSION_DRIVER=db` keeps sessions in `app_session`, which only the `fn_session_*` routines can touch. The session cookie is Secure when the request is HTTPS or the proxy says `X-Forwarded-Proto: https`. Only with `TRUST_PROXY=1` does the lock-out trust `X-Real-IP` / `X-Forwarded-For`; otherwise a visitor could fake them. `LOG_TO_STDERR=1` sends error details to stderr instead of a disk file. `DB_SSLMODE=require` encrypts the database connection.

**Check.**

```sql
SHOW log_connections; SHOW log_disconnections; SHOW log_statement;
SELECT actor_type, actor_id, action, table_name, created_at FROM lms.audit_log ORDER BY audit_id DESC LIMIT 10;
```

## Cross-cutting: patch management

PostgreSQL releases a minor version (18.x) about every three months with security and bug fixes. Minor updates keep the data format, so no dump and restore is needed.

1. Check what is installed:

   ```powershell
   psql -U postgres -c "SELECT version();"
   php -v
   ```

   This PC runs PostgreSQL 18.6 and PHP 8.4.27 (Nov 20, 2026).
2. Compare with the latest release at https://www.postgresql.org/support/versioning/ and https://www.php.net/downloads.
3. Back up first (see `database/backup.md`).
4. Update PostgreSQL with the EDB Windows installer for the newest 18.x (or Stack Builder from the Start menu). It stops the service, replaces the program files and starts it again. Update PHP with `winget upgrade PHP.PHP.8.4`.
5. Run `database\run_tests.ps1` and open `/health.php` to confirm everything still works.

Check once a month, and right away when a security release is announced.

## Extra security (optional, off by default)

Step 21 adds three things from the class document on database security, inside the `lms2` database: passwords handled by pgcrypto, a one-time code at sign-in, and row level security with a business-hours rule. Nothing here changes how the library works until a switch is turned on. With everything off, the database tests 1 to 27 and the smoke test give the same results as before.

| Feature | Where it lives | Switch | Default |
| --- | --- | --- | --- |
| Passwords with pgcrypto | `fn_register_user`, `fn_authenticate_user` (`database/04d_security.sql`) | `AUTH_PASSWORDS=db` in `.env` | `php`: PHP's `password_hash` and `password_verify` |
| One-time sign-in code (OTP) | table `user_otps`, `fn_generate_otp`, `fn_verify_otp`, the page `/verify_otp.php` | `OTP_LOGIN=staff` or `all` in `.env` | `off` |
| Row level security (RLS) | policies on `book_request`, `transaction`, `fine` and `message` | the `rls` row of the table `security_switch`, plus `DB_SET_ACTOR=1` in `.env` | off |
| Business-hours rule | restrictive policies on `transaction` and `fine`, and `fn_check_shift` in the routines | the `shift` row of `security_switch` | off |

The two switches in `security_switch` are changed only with SQL, by the database administrator. `lms_app` has no access to that table, so a bug or a hacked page cannot turn the protection off. Every change is written to `audit_log`.

### Passwords with pgcrypto

`fn_register_user` stores `crypt(password, gen_salt('bf', 12))` and `fn_authenticate_user` checks it with `crypt(typed, stored)`. pgcrypto is installed in its own schema, `extensions`, so rebuilding `lms` never removes it. The owner role `lms_owner` needs USAGE on that schema; `05_roles.sql` grants it.

- **Old and new hashes mix.** pgcrypto writes `$2a$`, PHP writes `$2y$`. They are the same bcrypt, and the database reads a `$2y$` hash as `$2a$`. Tested both ways, including passwords with accents, Japanese and an emoji. An Argon2 hash cannot be checked inside the database, so such an account counts as a wrong password in `db` mode.
- **The two routines never raise an error.** On a pooled connection (`DB_EMULATE_PREPARES=1`) PDO writes the typed password into the SQL text, and PostgreSQL logs that text when a statement fails. So both routines catch every error and return a status row (`ok`, `wrong`, `locked`, `inactive`, `error`; sign-up returns `ok`, `rule` or `error`). Nothing about a password reaches an error log.
- **An unknown email costs the same time as a known one.** `crypt()` always runs, against a fixed dummy hash when there is no such account. Measured here: about 420 ms for a wrong password, an unknown email and a right password alike.
- **The lock-out is the same.** 5 failed tries in 15 minutes per email and 20 per IP address (a success clears the email's count, not the address's), recorded in `login_attempt`.
- **Not covered.** Change password, Reset password and a librarian's temporary password are still hashed by PHP. Both formats verify, so nothing is lost.

### One-time sign-in codes (OTP)

With `OTP_LOGIN=staff` (librarians and admins) or `all`, a right password is not enough. The site emails a 6-digit code and nobody is signed in until it is typed on `/verify_otp.php`: no session, no `login` audit row and no Active label before that. After the code, a new session id is made, and `?next=` and "must change password" work as before.

- The code comes from `gen_random_bytes` (never `random()`), and only a bcrypt hash of it is stored in `user_otps`.
- A code works once, for 10 minutes, with 5 tries. A newer code cancels the older ones. At most 5 codes an hour per account.
- `fn_verify_otp` never raises an error either, because the typed code is also a parameter.
- Audit rows `otp_sent`, `otp_verified` and `otp_failed` never hold a code or a hash.
- On a developer's PC with `APP_ENV=dev` and the outbox mail driver, the page names the outbox file that holds the code, like Forgot your password does.

### Row level security (RLS)

With the `rls` switch on, a student or teacher sees and writes only the rows that belong to them in `book_request`, `transaction`, `fine` (through its loan) and `message`. Staff and the system (the overdue and expiry procedures) see everything. Someone nobody knows sees nothing. The reporting role `lms_report` still reads everything through the views. The policies recognise it by role membership, so a login granted `lms_report` reads everything too.

Who is acting comes from the same two settings the audit trigger uses, `app.actor_type` and `app.actor_id`. PHP sets them in `db_tx()` for every write. For reads, `DB_SET_ACTOR=1` sets them once per request.

Three details make it work here:

1. **The tables are FORCEd.** Every routine and view runs as the table owner, and an owner skips RLS unless the table is forced. Without `FORCE ROW LEVEL SECURITY` the policies would never apply to anything the site does.
2. **Policies read the switch, so off means yes.** After a build both switches are off and every policy answers yes. Each function in a policy is wrapped in `(SELECT ...)`, so PostgreSQL runs it once per statement instead of once per row. This matters: a first version that called a function for every row made a `count(*)` over 300,000 loans about 80 times slower (8.5 s instead of 0.1 s) even with the switch off. Now, on the same 300,000 loans, a read with the switches off takes as long as without RLS (about 0.1 s), a librarian with RLS on is about the same, and a student reading their own 300,000 loans takes 0.14 s.
3. **Reads carry the actor only with `DB_SET_ACTOR=1`.** Without it and with RLS on, member pages would come back empty. It is a session setting, so it is only safe on a connection that serves one visitor at a time. With `DB_EMULATE_PREPARES=1` (a transaction-mode pooler such as PgBouncer) connections are shared between visitors and the setting could reach someone else, so `db_set_actor()` refuses to set it there. The result is empty pages, never somebody else's rows. **Behind such a pooler keep `rls` off**, or use a direct or session-mode connection.

### Business-hours rule

With the `shift` switch on, loans, returns and fines can only be recorded during the desk hours. Admins and the system are exempt, and members still read their own loans at night.

- The hours are three settings, edited by an admin under Settings, "Desk hours": `shift_start` (HH:MM), `shift_end` (HH:MM, 24:00 allowed) and `shift_days` (1 = Monday to 7 = Sunday). They are separate from the free-text `library_hours`. A missing or malformed value falls back to 08:00 to 17:00, Monday to Friday. The clock is `Asia/Manila`.
- `fn_issue_book`, `fn_issue_book_direct`, `fn_return_book`, `fn_pay_fine`, `fn_waive_fine` and `fn_create_fine` call `fn_check_shift` first and refuse with a clear sentence: "The desk is closed right now. ... An admin can still do it."
- If a routine ever forgot that call, RESTRICTIVE policies on `transaction` and `fine` refuse the row anyway (the page shows "row-level security refused this change").

### What this does and does not protect

- **RLS protects against a page that forgets its WHERE**, so a member cannot be shown another member's request, loan, fine or message. It does **not** protect against someone who holds the `lms_app` password: that role can set `app.actor_type` itself, because any login can set a custom setting. Real per-person isolation would need a database login for every person. The switch table is out of reach of `lms_app`, so at least the protection cannot be switched off from the site.
- **OTP protects against a stolen or guessed password.** It does not help against a stolen session cookie or against someone with the `lms_app` password, who could ask for codes directly.
- **pgAdmin with nobody acting.** With RLS on and no `app.actor_type` set, the routines that take a staff id (`borrow_book`, `return_book`, `fn_issue_book`, `fn_issue_book_direct`, `fn_return_book`, `fn_create_fine`, `fn_pay_fine`, `fn_waive_fine` and the three deletes) act as that staff member for the call and put the settings back, so they work and the audit rows name the staff member. The read routines (`view_transactions`, `fn_list_fines`, `fn_get_*`) take no staff id and correctly show nothing: set `app.actor_type` and `app.actor_id` first, in the same transaction or statement (pgAdmin autocommits).
- **A superuser always skips RLS.** That is why `tests.sql` (which runs as a superuser) switches to `lms_app`, `lms_owner` and `lms_report` for checks 30 to 33. Backups with `pg_dump` and restores as a superuser are not affected.
- **pgcrypto is not the same as encryption at rest.** It makes the stored password hashes strong; it does not hide the rest of the data from someone who reads the disk.

### Adding it to a database that already exists

A new build (`reset.ps1`) includes everything. For a database that already has your data (for example `lms2`) use `database/migrate_security.sql` instead of a reset:

```powershell
& "C:\Program Files\PostgreSQL\18\bin\psql.exe" -U postgres -h localhost -d lms2 -f database\migrate_security.sql
```

- **It only adds.** pgcrypto, the tables `user_otps` and `security_switch`, three `shift_*` settings (only if missing), the new routines, the policies and the trigger that keeps an email unique across staff, students and teachers (an address already shared before stays as it is; only a new or changed email is checked). It also takes EXECUTE on `fn_delete_book`, `fn_delete_fine` and `delete_wrong_transaction` away from `lms_app`. No book, person, loan, fine, message, setting or password is changed, including every account's password and the `lms_app` password.
- **All or nothing, and safe to repeat.** It runs as one transaction. If a statement waits more than 20 seconds for a lock (the site is busy), the run stops and nothing has changed; run it again. A second successful run changes nothing.
- **Everything new is off afterwards.** Switch things on as described below.
- Take a backup first (`database/backup.md`). Never run `reset.ps1` to get these: it rebuilds the database and removes the data.

### Turning things on, off and back

Run these as the `postgres` superuser (pgAdmin or `psql`). Switching off is always safe and takes effect at once.

```sql
-- On (RLS also needs DB_SET_ACTOR=1 in .env, then restart the site):
UPDATE lms.security_switch SET is_on = true  WHERE switch_name = 'rls';
UPDATE lms.security_switch SET is_on = true  WHERE switch_name = 'shift';

-- Off:
UPDATE lms.security_switch SET is_on = false WHERE switch_name IN ('rls', 'shift');
```

- **Locked out because email is broken** (OTP on, no code arrives): set `OTP_LOGIN=off` in `.env` and restart the site. No SQL is needed because OTP is switched in `.env`.
- **Pages are empty or refuse everything** after turning RLS on: `DB_SET_ACTOR=1` is missing or refused on a pooled connection. Switch `rls` off with the SQL above.
- **Nobody can record loans** at night and you did not mean it: switch `shift` off with the SQL above, or fix the Desk hours under Settings.

**Check.** `database\run_tests.ps1` prints PASS for checks 28 to 33 (pgcrypto, one-time codes, RLS off, RLS on for reads, RLS on for writes, business hours). `php database\tools\smoke.php --otp --rls` also runs the site with the code step and with RLS switched on for a while.

## Before hardening and after hardening

| Area | Before hardening | After hardening |
| --- | --- | --- |
| Network | Listens on every network card (`*`) | Listens on `localhost` only; no firewall rule for 5432 |
| Authentication | SCRAM-SHA-256 rules, but the superuser password was a temporary value | SCRAM-SHA-256 everywhere, no `trust`, private superuser password, app password only in `.env`, sign-in lockout on the site |
| Authorization | Everything owned by `postgres`; PUBLIC can run functions by default | `lms_owner` owns everything, `lms_app` gets the minimum, `lms_report` reads views only, PUBLIC revoked |
| Attack surface | The site could have used the superuser | Site uses `lms_app` (not a superuser); only `plpgsql`; only needed login roles; secrets outside `public/` |
| Host files and logging | No connection or DDL logging | Data directory limited to the service account; connections, disconnections and DDL logged; `audit_log` records every change with its actor |
| Extra security (optional) | Passwords hashed only by PHP; every signed-in member could be shown any row a page forgot to filter | pgcrypto, one-time codes, row level security and a business-hours rule, all switched off by default and tested (checks 28 to 33) |
| Patch management | No routine | Version check, backup, minor update, tests, once a month |
