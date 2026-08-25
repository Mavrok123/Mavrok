import { withTransaction } from '../../db/withTransaction.js';
import { forbidden, notFound } from '../../lib/httpError.js';

// firms has no RLS (see mavrok_compliance_schema_v4.sql) — the Administrator
// Portal's "sees every client" requirement means firm-level access is decided
// here in the API, not by row filtering: administrators get every row,
// everyone else only the firms they actually belong to.
export async function listFirms(userId) {
  return withTransaction(userId, async (client) => {
    const { rows: adminRows } = await client.query('SELECT is_platform_administrator() AS is_admin');

    if (adminRows[0].is_admin) {
      const { rows } = await client.query('SELECT * FROM firms ORDER BY created_at DESC');
      return rows;
    }

    const { rows } = await client.query(
      `SELECT f.* FROM firms f
       JOIN firm_memberships fm ON fm.firm_id = f.id
       WHERE fm.user_id = $1 AND fm.status = 'active'
       ORDER BY f.created_at DESC`,
      [userId]
    );
    return rows;
  });
}

export async function getFirm(userId, firmId) {
  return withTransaction(userId, async (client) => {
    const { rows: accessRows } = await client.query('SELECT user_has_firm_access($1) AS ok', [firmId]);
    if (!accessRows[0].ok) throw notFound('Firm not found.');

    const { rows: firmRows } = await client.query('SELECT * FROM firms WHERE id = $1', [firmId]);
    if (firmRows.length === 0) throw notFound('Firm not found.');

    const { rows: renewals } = await client.query(
      'SELECT * FROM firm_renewal_dashboard WHERE firm_id = $1 ORDER BY renewal_due_on NULLS LAST',
      [firmId]
    );

    return { ...firmRows[0], regulatoryProfiles: renewals };
  });
}

// Admin-only: approves a self-registered firm off the Onboarding desk. firms
// carries no RLS, so this check is the ONLY thing standing between any
// logged-in user and re-flagging someone else's firm as verified — it must
// run before the UPDATE, not be assumed from the route being "admin-ish".
export async function verifyFirm(userId, firmId) {
  return withTransaction(userId, async (client) => {
    const { rows: adminRows } = await client.query('SELECT is_platform_administrator() AS is_admin');
    if (!adminRows[0].is_admin) throw forbidden('Only a platform administrator can verify a firm.');

    const { rows } = await client.query(
      `UPDATE firms SET status = 'active', verified_at = now(), verified_by_user_id = $1
       WHERE id = $2 AND status = 'pending_verify'
       RETURNING *`,
      [userId, firmId]
    );
    if (rows.length === 0) throw notFound('Firm not found or already verified.');
    return rows[0];
  });
}
