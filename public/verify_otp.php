<?php
declare(strict_types=1);

/*
 * Second step of sign-in (OTP_LOGIN in .env): type the 6-digit code that was emailed after the password was right.
 * Nobody is signed in until fn_verify_otp says ok: the session holds only "otp_pending" (who, and where to go next),
 * never a password or a code. A code works once, for 10 minutes, with 5 tries (fn_verify_otp, 04d_security.sql).
 */
require __DIR__ . '/../src/bootstrap.php';
require_once APP_SRC . '/mail.php';
require_once APP_SRC . '/partials/auth_page.php';

$me = current_user();
if ($me) {
    redirect(home_for($me));
}

$pending = $_SESSION['otp_pending'] ?? null;
if (!is_array($pending) || time() - (int) ($pending['started'] ?? 0) > 900) {
    unset($_SESSION['otp_pending']);
    flash('info', 'That sign-in took too long. Sign in again to get a new code.');
    redirect('/login.php');
}
$back = '/login.php?kind=' . ($pending['kind'] === 'staff' ? 'staff' : 'member');

$error = '';
$notice = '';
if (is_post()) {
    $action = post('action');
    if ($action === 'cancel') {
        unset($_SESSION['otp_pending']);
        redirect($back);
    }
    if ($action === 'resend') {
        $problem = otp_send((string) $pending['type'], (int) $pending['id']);
        if ($problem === null) {
            $pending['started'] = time();
            $_SESSION['otp_pending'] = $pending;
            $notice = 'We sent a new code. The older one no longer works.';
        } else {
            $error = $problem;
        }
    } else {
        // fn_verify_otp never raises an error, so the typed code cannot end up in an error log.
        $r = q_row('SELECT * FROM fn_verify_otp(:t, :id, :c, CAST(:ip AS inet))', [
            ':t' => (string) $pending['type'], ':id' => (int) $pending['id'],
            ':c' => mb_substr(preg_replace('/\s+/', '', post('code')), 0, 12), ':ip' => client_ip(),
        ]);
        switch ($r['status'] ?? 'error') {
            case 'ok':
                complete_login((string) $pending['kind'], (string) $pending['email'], (string) $pending['type'], (int) $pending['id'], client_ip());
                $next = safe_next((string) ($pending['next'] ?? ''));
                unset($_SESSION['otp_pending'], $_SESSION['otp_file']);
                $user = current_user();
                redirect($user && $user['must_change_password'] ? '/change_password.php' : (next_for($user, $next) ?: home_for($user)));
            case 'wrong':
                $left = (int) $r['tries_left'];
                $error = 'That code is not right. ' . ($left === 1 ? '1 try is left.' : "$left tries are left.");
                break;
            case 'locked':
                unset($_SESSION['otp_pending'], $_SESSION['otp_file']);
                flash('error', 'Too many wrong codes. Sign in again to get a new code.');
                redirect($back);
            case 'expired':
                unset($_SESSION['otp_pending'], $_SESSION['otp_file']);
                flash('error', 'That code ran out or was replaced. Sign in again to get a new code.');
                redirect($back);
            default:
                log_line('sign-in code: fn_verify_otp failed, SQLSTATE ' . ($r['error_code'] ?? 'unknown'));
                $error = 'We could not check the code just now. Please try again.';
        }
    }
}

$demoFile = is_dev() && mail_driver() === 'outbox' ? ($_SESSION['otp_file'] ?? null) : null;

auth_page_start('Enter your code');
?>
    <form class="login-form" method="post" action="/verify_otp.php" novalidate>
      <h2>Check your email</h2>
      <?= csrf_field() ?>
      <p class="help-text auth-lead">We sent a 6-digit code to <strong><?= h((string) $pending['masked']) ?></strong>. It works once, for 10 minutes.</p>

      <?php if ($error !== ''): ?>
        <div class="alert alert-error" role="alert" id="otp-error"><?= icon('alert') ?><p><?= h($error) ?></p></div>
      <?php elseif ($notice !== ''): ?>
        <div class="alert alert-success" role="status"><?= icon('mail') ?><p><?= h($notice) ?></p></div>
      <?php endif; ?>

      <div class="field">
        <label for="code">Sign-in code</label>
        <input id="code" name="code" type="text" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9 ]*" maxlength="12"
               required autofocus<?= $error !== '' ? ' aria-invalid="true" aria-describedby="otp-error"' : '' ?>>
      </div>
      <button class="btn btn-primary btn-block" type="submit" name="action" value="verify">Sign in</button>

      <?php if ($demoFile): ?>
        <section class="demo-box" aria-labelledby="demo-title">
          <h3 id="demo-title">Demo mode</h3>
          <p>APP_ENV is dev and MAIL_DRIVER is outbox, so no email was sent. The code is in
             <code>storage/outbox/<?= h($demoFile) ?></code>.</p>
        </section>
      <?php endif; ?>

      <p class="help-text auth-switch">
        No email? Check your Junk or Spam folder, or
        <button class="btn-link" type="submit" name="action" value="resend" formnovalidate>send a new code</button>.
        <br><button class="btn-link" type="submit" name="action" value="cancel" formnovalidate>Back to sign in</button>
      </p>
    </form>
<?php
auth_page_end();
