import { withTransaction } from '../../db/withTransaction.js';

// deadline_dashboard is a view over `deadlines`; the RLS policies on the
// underlying table still apply to every query that touches it, view or not.
export async function listDeadlines(userId, { firmId } = {}) {
  return withTransaction(userId, async (client) => {
    const { rows } = await client.query(
      `SELECT * FROM deadline_dashboard
       WHERE ($1::uuid IS NULL OR firm_id = $1)
       ORDER BY due_at`,
      [firmId ?? null]
    );
    return rows;
  });
}
