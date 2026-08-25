import { forbidden } from './httpError.js';

// Resolves the caller's active firm_memberships row for a given firm — needed
// anywhere a write records *who* did it (task_comments.author_membership_id,
// task_extension_requests.requested_by_membership_id, etc.), since those columns
// point at a membership, not a user, to keep multi-firm identity unambiguous.
export async function requireMembership(client, userId, firmId) {
  const { rows } = await client.query(
    "SELECT id FROM firm_memberships WHERE user_id = $1 AND firm_id = $2 AND status = 'active'",
    [userId, firmId]
  );
  if (rows.length === 0) throw forbidden('Not a member of this firm.');
  return rows[0].id;
}
