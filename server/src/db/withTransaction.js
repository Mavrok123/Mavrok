import { pool } from './pool.js';

/**
 * Runs `fn` inside a single Postgres transaction with `app.user_id` set for its
 * duration, via `set_config(..., true)` — the third argument makes it transaction-local,
 * matching what app_current_user_id() (and every RLS policy built on it) expects.
 * Pass `userId` as null/undefined for unauthenticated flows (e.g. signup, login) —
 * app_current_user_id() then resolves to NULL and every RLS check that requires
 * a real user correctly denies.
 */
export async function withTransaction(userId, fn) {
  const client = await pool.connect();
  try {
    await client.query('BEGIN');
    await client.query('SELECT set_config($1, $2, true)', ['app.user_id', userId ?? '']);
    const result = await fn(client);
    await client.query('COMMIT');
    return result;
  } catch (err) {
    await client.query('ROLLBACK').catch(() => {});
    throw err;
  } finally {
    client.release();
  }
}
