import { withTransaction } from '../../db/withTransaction.js';
import { requireMembership } from '../../lib/membership.js';
import { notFound } from '../../lib/httpError.js';

// "My tasks": tasks where the caller is the assignee, not everything RLS would
// let them see (a section head can see the whole section's tasks via RLS, but
// that's a different screen).
export async function listMyTasks(userId, { status } = {}) {
  return withTransaction(userId, async (client) => {
    const { rows } = await client.query(
      `SELECT t.*
       FROM tasks t
       JOIN task_assignees ta ON ta.task_id = t.id AND ta.assignment_role = 'assignee'
       JOIN firm_memberships fm ON fm.id = ta.membership_id
       WHERE fm.user_id = $1 AND fm.status = 'active'
         AND ($2::text IS NULL OR t.status = $2)
       ORDER BY t.due_at NULLS LAST, t.created_at DESC`,
      [userId, status ?? null]
    );
    return rows;
  });
}

// RLS (user_can_view_task) decides whether a row comes back at all, so "not
// visible" and "doesn't exist" both land here as a 404 — nothing to leak either way.
export async function getTask(userId, taskId) {
  return withTransaction(userId, async (client) => {
    const { rows } = await client.query('SELECT * FROM tasks WHERE id = $1', [taskId]);
    if (rows.length === 0) throw notFound('Task not found.');
    const task = rows[0];

    const { rows: comments } = await client.query(
      `SELECT tc.id, tc.body, tc.internal_only, tc.created_at, fm.id AS author_membership_id, u.full_name AS author_name
       FROM task_comments tc
       LEFT JOIN firm_memberships fm ON fm.id = tc.author_membership_id
       LEFT JOIN users u ON u.id = fm.user_id
       WHERE tc.task_id = $1
       ORDER BY tc.created_at ASC`,
      [taskId]
    );

    const { rows: extensionRequests } = await client.query(
      'SELECT * FROM task_extension_requests WHERE task_id = $1 ORDER BY created_at DESC',
      [taskId]
    );

    return { ...task, comments, extensionRequests };
  });
}

// RLS (tasks_update_policy -> user_can_manage_task) covers assignees updating
// their own task, section heads, and admins in one WHERE clause — this query
// simply relies on it. A 0-row UPDATE means "not visible or not permitted".
export async function updateTaskProgress(userId, taskId, { progressPercent, status }) {
  return withTransaction(userId, async (client) => {
    const { rows } = await client.query(
      `UPDATE tasks SET
         progress_percent = COALESCE($1, progress_percent),
         status = COALESCE($2, status),
         completed_at = CASE WHEN $2 = 'completed' THEN now() ELSE completed_at END
       WHERE id = $3
       RETURNING *`,
      [progressPercent ?? null, status ?? null, taskId]
    );
    if (rows.length === 0) throw notFound('Task not found.');

    if (status) {
      await client.query(
        `INSERT INTO task_status_history (task_id, to_status, changed_by_membership_id)
         SELECT $1, $2, fm.id FROM firm_memberships fm WHERE fm.user_id = $3 AND fm.firm_id = $4 AND fm.status = 'active'`,
        [taskId, status, userId, rows[0].firm_id]
      );
    }
    return rows[0];
  });
}

export async function addComment(userId, taskId, { body, internalOnly }) {
  return withTransaction(userId, async (client) => {
    const { rows: taskRows } = await client.query('SELECT firm_id FROM tasks WHERE id = $1', [taskId]);
    if (taskRows.length === 0) throw notFound('Task not found.');

    const membershipId = await requireMembership(client, userId, taskRows[0].firm_id);
    const { rows } = await client.query(
      `INSERT INTO task_comments (task_id, author_membership_id, body, internal_only)
       VALUES ($1, $2, $3, $4) RETURNING *`,
      [taskId, membershipId, body, internalOnly ?? false]
    );
    return rows[0];
  });
}

export async function requestExtension(userId, taskId, { requestedDueAt, reason }) {
  return withTransaction(userId, async (client) => {
    const { rows: taskRows } = await client.query('SELECT firm_id FROM tasks WHERE id = $1', [taskId]);
    if (taskRows.length === 0) throw notFound('Task not found.');

    const membershipId = await requireMembership(client, userId, taskRows[0].firm_id);
    const { rows } = await client.query(
      `INSERT INTO task_extension_requests (task_id, requested_by_membership_id, requested_due_at, reason)
       VALUES ($1, $2, $3, $4) RETURNING *`,
      [taskId, membershipId, requestedDueAt, reason]
    );
    return rows[0];
  });
}
