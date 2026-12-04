# LibraryInventorySystem

A web system for a school library, built by a group of people at Cebu Technological University.

Librarians and admins manage books, students, teachers and staff, approve or reject book requests with a message to the borrower, issue and return books, and collect fines. Students and teachers browse the catalog, request books, read the library's messages and see what they have borrowed and owe. The library rules (limits, reservations, fines, who may do what) live in PostgreSQL routines, so no page can break them, and every change is written to an audit trail.

Built with PHP 8.2+ (no framework), PostgreSQL 15+, HTML, CSS and a little plain JavaScript.

## Requirements (Windows)

- PHP 8.2 or newer with the `pdo_pgsql` and `pgsql` extensions switched on
- PostgreSQL 15 or newer (pgAdmin 4 is useful for looking at the data)
- Git (optional, to clone the project)

## Set up in 6 steps

1. **Install PHP and PostgreSQL.** In PowerShell: `winget install PHP.PHP.8.4` and `winget install PostgreSQL.PostgreSQL.18` (or use the installers from php.net and postgresql.org). Remember the `postgres` password you choose. XAMPP or Laragon also work for PHP.
2. **Switch on the database driver.** Open the `php.ini` next to `php.exe` (copy `php.ini-development` to `php.ini` if there is none) and remove the `;` in front of `extension=pdo_pgsql`, `extension=pgsql` and `extension=mbstring`. Check with `php -m`: both pgsql lines must be listed.
3. **Get the project** into a folder named `library2` (copy the folder).
4. **Create `.env`.** In the `library2` folder, copy `.env.example` to `.env` and fill it in:
   - `PGPASSWORD`: the `postgres` password from step 1
   - `APP_DB_PASS` and `DB_PASS`: the same long random value (letters and digits, at least 12)
   - `OFFICE_ADMIN_EMAIL` and `OFFICE_ADMIN_PASSWORD`: the only account, the office admin (password at least 8 characters, 14 when `APP_ENV=prod`)
   - leave `DB_USER=lms_app`; `.env` is never committed
5. **Build the database:** `powershell -ExecutionPolicy Bypass -File database\reset.ps1` (Git Bash: `bash database/reset.sh`). It creates the database named by `DB_NAME` in `.env` (`lms2` in this copy), the tables, routines, views, audit triggers and the three roles, the 229-title catalog and the office admin, the only account. Run it again any time to start fresh (it deletes all data).
6. **Start the site:** `php -S localhost:8000 -t public`, then open http://localhost:8000. (With XAMPP or Laragon, point the site at the `public` folder.)

Check it: `php database\tools\smoke.php` right after `database\reset.ps1` signs in as the office admin, signs up, signs in, requests, approves, issues, returns, resets a password and locks sign-in through the real pages, and prints PASS or FAIL for each (run `database\reset.ps1` again afterwards). http://localhost:8000/health.php says OK, and `powershell -ExecutionPolicy Bypass -File database\run_tests.ps1` prints 51 PASS lines.

## The account

A reset makes one account, the office admin:

| Email | Role | Password |
| --- | --- | --- |
| `OFFICE_ADMIN_EMAIL` in `.env` | Admin, named Library Management Office: everything, including staff accounts, Settings, Activity, copy limits and deleting users | `OFFICE_ADMIN_PASSWORD` in `.env` |

There are no sample students or teachers: make your own with **Create an account** (Member side) or in Manage Users. This copy (library2) has no shared demo accounts. The library starts with 229 titles in 22 categories (606 copies, all on the shelf): 12 books from `06_seed.sql` and 217 real college textbooks and references from `07_seed_catalog.sql`. `reset.ps1 -NoSeed` (or `NO_SEED=1 bash database/reset.sh`) builds an empty database without books or the office admin.

Anyone can make a student or teacher account with **Create an account** on the sign-in page (Member side). Staff accounts are only made by an admin in Manage Users.

## Folder map

```
library2/
  README.md          this file
  .env.example       settings to copy into .env (never commit .env)
  docs/
    SPEC.md          the database: 17 tables, routines, views, roles, message presets
    ERD.md           entity relationship diagram (Mermaid)
    HARDENING.md     database hardening: five layers, before and after
    TESTS.md         tests to run by hand, all ticked
    MEMBER_TASKS.md  who owns which table: its Create and Read functions and pages
  database/
    01_schema.sql … 07_seed_catalog.sql   tables, routines, views, audit, sign-in routines (04b_auth.sql),
                                  one file per group member (04c_1 to 04c_7, below), roles, seed data (06 and 07, run in order)
    04c_2_book_surban.sql                 Book: Rochie Ann B. Surban
    04c_3_student_teacher_abalde.sql      Student and Teacher: Beverly Kate Abalde
    04c_4_staff_cafino.sql                Staff: Khem Cafino
    04c_5_transaction_pugnaria.sql        Transaction: Kirk Pugnaria
    04c_6_fine_jaramel.sql                Fine: Danriel Jaramel
                                  (04c_1_helpers.sql holds what they share, 04c_7_revoke_public.sql the PUBLIC revoke)
    tests.sql        database checks (PASS/FAIL), run with run_tests.ps1 on a scratch copy
    reset.ps1 / reset.sh          rebuild the database
    run_tests.ps1 / run_tests.sh  rebuild a scratch copy (lms2_test) and run tests.sql
    seed_passwords.php            gives the office admin OFFICE_ADMIN_PASSWORD
    migrate_security.sql          adds the extra security layer and the class-document names to an existing database
    tools/test_mail.php           send one test email through Brevo
    tools/mail_status.php         what Brevo did with a message (delivered, bounced, ...)
    tools/verify_isbns.php        check every ISBN's check digit and title with Open Library
    tools/smoke.php               end-to-end test through HTTP (starts its own php -S with the outbox)
    backup.md        pg_dump and restore commands
  src/               PHP code outside the web root: config, database, sign-in, CSRF, helpers, page parts
  public/            the web root
    login.php, logout.php, signup.php, forgot_password.php, reset_password.php, change_password.php, health.php, styleguide.php
    librarian/       staff pages (dashboard, books, users, requests, issue, issued, fines, status, export, messages, profile, settings, activity)
    member/          student and teacher pages (home, catalog, requests, messages, borrowed, profile)
    api/             JSON endpoints for the pop-ups
    assets/          css, js, self-hosted fonts, book drawings
  storage/logs/      error details when APP_ENV=prod (not committed)
  storage/outbox/    emails written as text files when MAIL_DRIVER=outbox (not committed)
```

## Security in short

Every query uses prepared statements; every page checks the role; every form carries a CSRF token; output is escaped; passwords use `password_hash`; five failed sign-ins lock sign-in for 15 minutes; the site connects as `lms_app`, which can only change state through the database routines. Signing in, signing up, signing out and password resets also run through routines (`database/04b_auth.sql`): reset links are random, stored only as a sha256, work once for 30 minutes, and the page never says whether an email has an account. See docs/HARDENING.md for the server side.

## Extra security (optional, off by default)

The database can also do three things from the class document on database security. They stay off until you switch them on, and the normal tests give the same results without them.

- **pgcrypto passwords**: `AUTH_PASSWORDS=db` in `.env` makes sign-up and sign-in hash and check passwords inside the database.
- **One-time sign-in code (OTP)**: `OTP_LOGIN=staff` (or `all`) emails a 6-digit code after the password. Locally it is written to `storage/outbox/`.
- **Row level security and a business-hours rule**: switched on with SQL by the database administrator. See `docs/HARDENING.md`, "Extra security", for how, what it protects and what it does not, and how to switch it off again.

## Email: outbox or Brevo

`MAIL_DRIVER` in `.env` decides where email goes (`src/mail.php`):

- `outbox` (the default): each message is written to `storage/outbox/<time>-<random>.txt`. Nothing leaves the PC. On a developer PC (`APP_ENV=dev`), Forgot your password also shows a **Demo mode** box with the reset link and the file name.
- `brevo`: the message is sent through Brevo's API. If Brevo refuses it or cannot be reached, the message is written to the outbox instead, a one-line note with only the HTTP status goes to `storage/logs/`, and the page still shows its normal answer.

A real environment variable wins over `.env`, so `MAIL_DRIVER=outbox` can be forced for a test without editing the file.

## Real password-reset email

The Brevo account, sender and key for this project already exist. To set it up again on another account:

1. Create a free account at brevo.com.
2. Go to **Senders, Domains & Dedicated IPs** and open the **Senders** tab (not Domains: that tab only accepts a domain you own). Add a sender with a mailbox you can open, then type the 6-digit code Brevo emails to it.
3. Go to **SMTP & API**, **API keys**, and generate a key with **Access** set to **Restricted** and **Transactional email** set to **All**. Copy it; Brevo shows it once.
4. In `.env` set `MAIL_FROM` (the verified sender), `MAIL_FROM_NAME` and `BREVO_API_KEY`. Keep `MAIL_DRIVER=outbox` for now. Never commit `.env` and never paste the key anywhere else; if it leaks, delete it in Brevo and make a new one.
5. Run `php database\tools\test_mail.php you@example.com`. It always uses Brevo and prints `OK  HTTP 201  messageId <...>`, or a short error (never the key). A 201 means Brevo accepted the message, not that it was delivered.
6. Run `php database\tools\mail_status.php "<messageId>"` (or the address) to see what happened: requests, delivered, deferred, bounce, blocked. A 401 or 403 there means the key cannot read the email logs.
7. Set `MAIL_DRIVER=brevo`, restart `php -S`, and try **Forgot your password?** on the sign-in page.

**Why the email may come from a Brevo address or land in Junk.** Gmail, Outlook and other free-mail providers publish rules (DMARC) that forbid other services from sending in their name. So Brevo replaces a free-mail sender with its own sending address, and receiving servers treat the message with suspicion. That is expected with a free-mail sender, so check Junk. The real fix is a domain you own: add it in Brevo under Domains, publish the DKIM and DMARC records Brevo gives you, and then only `MAIL_FROM` changes.

**If PHP on Windows reports a certificate problem.** `src/mail.php` keeps certificate checks on and, on Windows, uses the Windows certificate store (`CURLSSLOPT_NATIVE_CA`). If that is not enough, download `cacert.pem` from https://curl.se/docs/caextract.html, save it next to `php.exe` (for example `C:\php\extras\ssl\cacert.pem`), and in `php.ini` set both `curl.cainfo` and `openssl.cafile` to that path. Never switch verification off.

## Lost admin password

1. On the sign-in page, choose **Librarian/Admin**, click **Forgot your password?** and type the admin email. Reset links work for staff too, as long as you can open that mailbox (with `MAIL_DRIVER=outbox`, the link is in `storage/outbox/`).
2. Or sign in as another admin (if you made one in Manage Users), open Manage Users, Staff, and use **Reset password** on the locked-out admin. They choose a new password at the next sign-in.
3. You can also rebuild everything with `database\reset.ps1`, which gives the office admin `OFFICE_ADMIN_PASSWORD` again (this deletes all data).
