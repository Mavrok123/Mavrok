import { withTransaction } from '../../db/withTransaction.js';

// Backs the "choose your portal" screen right after login — one query against
// the view that already folds together entitlements, role grants and overrides.
export async function getMyPortals(userId) {
  return withTransaction(userId, async (client) => {
    const { rows } = await client.query(
      `SELECT firm_id, membership_id, portal_code, portal_name, route, sort_order
       FROM user_effective_portals
       WHERE user_id = $1
       ORDER BY sort_order`,
      [userId]
    );
    return rows;
  });
}
