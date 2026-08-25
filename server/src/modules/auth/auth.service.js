import { withTransaction } from '../../db/withTransaction.js';
import { hashPassword, verifyPassword } from '../../lib/password.js';
import {
  generateOpaqueToken,
  generateOtp,
  hashToken,
  refreshTokenExpiry,
  signAccessToken
} from '../../lib/tokens.js';
import { slugify } from '../../lib/slug.js';
import { badRequest, conflict, unauthorized } from '../../lib/httpError.js';
import { config } from '../../config.js';

const OTP_TTL_MINUTES = 10;
const OTP_MAX_ATTEMPTS = 5;
const LOGIN_MAX_ATTEMPTS = 5;
const LOGIN_LOCKOUT_MINUTES = 15;

// A placeholder no one can ever log in with — the row exists so verification_codes
// can reference it before the person has chosen a real password (users.password_hash
// is NOT NULL by design; see mavrok_compliance_schema_v4.sql).
function unusablePasswordHash() {
  return hashPassword(generateOpaqueToken());
}

async function issueSession(client, userId, meta = {}) {
  const accessToken = signAccessToken(userId);
  const refreshToken = generateOpaqueToken();
  await client.query(
    `INSERT INTO user_sessions (user_id, refresh_token_hash, user_agent, ip_address, expires_at)
     VALUES ($1, $2, $3, $4, $5)`,
    [userId, hashToken(refreshToken), meta.userAgent ?? null, meta.ipAddress ?? null, refreshTokenExpiry()]
  );
  return { accessToken, refreshToken };
}

function sendOtpEmail(email, purpose, otp) {
  // Stub: wire up a real mail provider here. Never log OTPs in production.
  if (config.env !== 'production') {
    console.log(`[dev] OTP for ${email} (${purpose}): ${otp}`);
  }
}

export async function startSignup({ email }) {
  return withTransaction(null, async (client) => {
    const { rows: existing } = await client.query('SELECT id, status FROM users WHERE lower(email) = lower($1)', [email]);

    let userId;
    if (existing.length === 0) {
      const { rows } = await client.query(
        `INSERT INTO users (email, password_hash, full_name, status)
         VALUES ($1, $2, '', 'invited') RETURNING id`,
        [email, await unusablePasswordHash()]
      );
      userId = rows[0].id;
    } else if (existing[0].status === 'invited') {
      userId = existing[0].id;
    } else {
      throw conflict('An account with this email already exists. Try logging in instead.');
    }

    const otp = generateOtp();
    await client.query(
      `INSERT INTO verification_codes (user_id, purpose, code_hash, expires_at)
       VALUES ($1, 'email_verify', $2, now() + interval '${OTP_TTL_MINUTES} minutes')`,
      [userId, hashToken(otp)]
    );

    sendOtpEmail(email, 'email_verify', otp);
    return { sent: true, ...(config.env !== 'production' ? { devOtp: otp } : {}) };
  });
}

export async function verifySignupOtp({ email, code }) {
  return withTransaction(null, async (client) => {
    const { rows: users } = await client.query(
      "SELECT id, status, email_verified_at FROM users WHERE lower(email) = lower($1)",
      [email]
    );
    if (users.length === 0) throw badRequest('No signup in progress for this email.');
    const user = users[0];
    if (user.status !== 'invited') throw badRequest('This email is already verified. Please log in.');

    const { rows: codes } = await client.query(
      `SELECT id, code_hash, attempt_count FROM verification_codes
       WHERE user_id = $1 AND purpose = 'email_verify' AND consumed_at IS NULL AND expires_at > now()
       ORDER BY created_at DESC LIMIT 1 FOR UPDATE`,
      [user.id]
    );
    if (codes.length === 0) throw badRequest('No active verification code. Request a new one.');
    const otpRow = codes[0];
    if (otpRow.attempt_count >= OTP_MAX_ATTEMPTS) throw badRequest('Too many attempts. Request a new code.');

    if (hashToken(code) !== otpRow.code_hash) {
      await client.query('UPDATE verification_codes SET attempt_count = attempt_count + 1 WHERE id = $1', [otpRow.id]);
      throw badRequest('Incorrect code.');
    }

    await client.query('UPDATE verification_codes SET consumed_at = now() WHERE id = $1', [otpRow.id]);
    await client.query('UPDATE users SET email_verified_at = now() WHERE id = $1 AND email_verified_at IS NULL', [user.id]);
    return { verified: true };
  });
}

export async function completeSignup(input, meta) {
  return withTransaction(null, async (client) => {
    const { rows: users } = await client.query(
      'SELECT id, status, email_verified_at FROM users WHERE lower(email) = lower($1)',
      [input.email]
    );
    if (users.length === 0 || users[0].status !== 'invited' || !users[0].email_verified_at) {
      throw badRequest('Verify your workspace email before completing signup.');
    }
    const userId = users[0].id;

    const { rows: entityTypes } = await client.query(
      'SELECT id FROM entity_types WHERE code = $1 AND is_active = true',
      [input.entityTypeCode]
    );
    if (entityTypes.length === 0) throw badRequest('Unknown intermediary category.');

    const { rows: firmRows } = await client.query(
      `INSERT INTO firms (name, slug, firm_type, status)
       VALUES ($1, $2, 'client', 'pending_verify') RETURNING id, name, status`,
      [input.companyName, slugify(input.companyName)]
    );
    const firm = firmRows[0];

    await client.query(
      `INSERT INTO firm_regulatory_profiles (firm_id, entity_type_id, licence_no, registration_kind)
       VALUES ($1, $2, $3, 'fixed_term')`,
      [firm.id, entityTypes[0].id, input.licenceNo ?? null]
    );

    await client.query(
      `UPDATE users SET full_name = $1, phone = $2, password_hash = $3, status = 'active' WHERE id = $4`,
      [input.fullName, input.phone ?? null, await hashPassword(input.password), userId]
    );

    const { rows: membershipRows } = await client.query(
      `INSERT INTO firm_memberships (firm_id, user_id, status, joined_at)
       VALUES ($1, $2, 'active', now()) RETURNING id`,
      [firm.id, userId]
    );
    const membershipId = membershipRows[0].id;

    const { rows: roleRows } = await client.query(
      "SELECT id FROM roles WHERE code = 'client_owner' AND firm_id IS NULL"
    );
    await client.query(
      'INSERT INTO membership_roles (membership_id, role_id) VALUES ($1, $2)',
      [membershipId, roleRows[0].id]
    );

    const session = await issueSession(client, userId, meta);
    return {
      ...session,
      user: { id: userId, email: input.email, fullName: input.fullName },
      firm: { id: firm.id, name: firm.name, status: firm.status }
    };
  });
}

export async function login({ email, password }, meta) {
  return withTransaction(null, async (client) => {
    const { rows } = await client.query(
      `SELECT id, email, password_hash, full_name, status, failed_login_count, locked_until
       FROM users WHERE lower(email) = lower($1) FOR UPDATE`,
      [email]
    );
    if (rows.length === 0) throw unauthorized('Invalid email or password.');
    const user = rows[0];

    if (user.locked_until && new Date(user.locked_until) > new Date()) {
      throw unauthorized('Account temporarily locked from too many failed attempts. Try again later.');
    }
    if (user.status === 'invited') throw unauthorized('Finish signing up and verify your email first.');
    if (user.status !== 'active') throw unauthorized('This account is not active. Contact your administrator.');

    const ok = await verifyPassword(password, user.password_hash);
    if (!ok) {
      const attempts = user.failed_login_count + 1;
      const lock = attempts >= LOGIN_MAX_ATTEMPTS;
      await client.query(
        `UPDATE users SET failed_login_count = $1,
         locked_until = ${lock ? `now() + interval '${LOGIN_LOCKOUT_MINUTES} minutes'` : 'NULL'}
         WHERE id = $2`,
        [attempts, user.id]
      );
      throw unauthorized('Invalid email or password.');
    }

    await client.query(
      'UPDATE users SET failed_login_count = 0, locked_until = NULL, last_login_at = now() WHERE id = $1',
      [user.id]
    );

    const session = await issueSession(client, user.id, meta);
    return { ...session, user: { id: user.id, email: user.email, fullName: user.full_name } };
  });
}

export async function refresh({ refreshToken }, meta) {
  return withTransaction(null, async (client) => {
    const hash = hashToken(refreshToken);
    const { rows } = await client.query(
      `SELECT id, user_id FROM user_sessions
       WHERE refresh_token_hash = $1 AND revoked_at IS NULL AND expires_at > now() FOR UPDATE`,
      [hash]
    );
    if (rows.length === 0) throw unauthorized('Invalid or expired session.');
    const session = rows[0];

    const { rows: users } = await client.query('SELECT id, status FROM users WHERE id = $1', [session.user_id]);
    if (users.length === 0 || users[0].status !== 'active') throw unauthorized('Account is not active.');

    // Rotate: the old refresh token is single-use.
    await client.query('UPDATE user_sessions SET revoked_at = now() WHERE id = $1', [session.id]);
    return issueSession(client, session.user_id, meta);
  });
}

export async function logout({ refreshToken }) {
  await withTransaction(null, async (client) => {
    await client.query(
      'UPDATE user_sessions SET revoked_at = now() WHERE refresh_token_hash = $1 AND revoked_at IS NULL',
      [hashToken(refreshToken)]
    );
  });
  return { success: true };
}

export async function forgotPassword({ email }) {
  await withTransaction(null, async (client) => {
    const { rows } = await client.query(
      "SELECT id FROM users WHERE lower(email) = lower($1) AND status = 'active'",
      [email]
    );
    if (rows.length === 0) return; // Don't reveal whether the email exists.

    const otp = generateOtp();
    await client.query(
      `INSERT INTO verification_codes (user_id, purpose, code_hash, expires_at)
       VALUES ($1, 'password_reset', $2, now() + interval '${OTP_TTL_MINUTES} minutes')`,
      [rows[0].id, hashToken(otp)]
    );
    sendOtpEmail(email, 'password_reset', otp);
  });
  // Always the same response, whether or not the email was found.
  return { sent: true };
}

export async function resetPassword({ email, code, newPassword }) {
  return withTransaction(null, async (client) => {
    const { rows: users } = await client.query(
      "SELECT id FROM users WHERE lower(email) = lower($1) AND status = 'active'",
      [email]
    );
    if (users.length === 0) throw badRequest('Invalid code.');
    const userId = users[0].id;

    const { rows: codes } = await client.query(
      `SELECT id, code_hash, attempt_count FROM verification_codes
       WHERE user_id = $1 AND purpose = 'password_reset' AND consumed_at IS NULL AND expires_at > now()
       ORDER BY created_at DESC LIMIT 1 FOR UPDATE`,
      [userId]
    );
    if (codes.length === 0) throw badRequest('No active reset code. Request a new one.');
    const otpRow = codes[0];
    if (otpRow.attempt_count >= OTP_MAX_ATTEMPTS) throw badRequest('Too many attempts. Request a new code.');

    if (hashToken(code) !== otpRow.code_hash) {
      await client.query('UPDATE verification_codes SET attempt_count = attempt_count + 1 WHERE id = $1', [otpRow.id]);
      throw badRequest('Invalid code.');
    }

    await client.query('UPDATE verification_codes SET consumed_at = now() WHERE id = $1', [otpRow.id]);
    await client.query('UPDATE users SET password_hash = $1 WHERE id = $2', [await hashPassword(newPassword), userId]);
    // A password change invalidates every existing session.
    await client.query('UPDATE user_sessions SET revoked_at = now() WHERE user_id = $1 AND revoked_at IS NULL', [userId]);
    return { reset: true };
  });
}

export async function getMe(userId) {
  return withTransaction(userId, async (client) => {
    const { rows: users } = await client.query(
      'SELECT id, email, full_name, status, mfa_enabled FROM users WHERE id = $1',
      [userId]
    );
    if (users.length === 0) throw unauthorized();

    const { rows: adminRows } = await client.query('SELECT is_platform_administrator() AS is_admin');
    const { rows: memberships } = await client.query(
      `SELECT fm.id AS membership_id, f.id AS firm_id, f.name AS firm_name, f.status AS firm_status,
              coalesce(array_agg(r.code) FILTER (WHERE r.code IS NOT NULL), '{}') AS roles
       FROM firm_memberships fm
       JOIN firms f ON f.id = fm.firm_id
       LEFT JOIN membership_roles mr ON mr.membership_id = fm.id
       LEFT JOIN roles r ON r.id = mr.role_id
       WHERE fm.user_id = $1 AND fm.status = 'active'
       GROUP BY fm.id, f.id, f.name, f.status`,
      [userId]
    );

    return { ...users[0], isPlatformAdministrator: adminRows[0].is_admin, memberships };
  });
}
