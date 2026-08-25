import { withTransaction } from '../../db/withTransaction.js';

const MAX_LIMIT = 200;
const DEFAULT_LIMIT = 50;

// `circulars` carries no RLS (it's a global/platform table, unlike firm_circulars),
// so this is a plain authenticated read — every signed-in user sees the same catalog.
export async function listCirculars(userId, { regulatorCode, dept, fromDate, toDate, q, limit } = {}) {
  const cappedLimit = Math.min(Number(limit) || DEFAULT_LIMIT, MAX_LIMIT);

  return withTransaction(userId, async (client) => {
    const { rows } = await client.query(
      `SELECT c.*, r.code AS regulator_code, r.name AS regulator_name
       FROM circulars c
       JOIN regulators r ON r.id = c.regulator_id
       WHERE ($1::text IS NULL OR r.code = $1)
         AND ($2::text IS NULL OR c.metadata->>'fileDept' = $2)
         AND ($3::date IS NULL OR c.issue_date >= $3)
         AND ($4::date IS NULL OR c.issue_date <= $4)
         AND ($5::text IS NULL OR c.title ILIKE '%' || $5 || '%' OR c.circular_number ILIKE '%' || $5 || '%')
       ORDER BY c.issue_date DESC, c.created_at DESC
       LIMIT $6`,
      [regulatorCode ?? null, dept ?? null, fromDate ?? null, toDate ?? null, q ?? null, cappedLimit]
    );
    return rows;
  });
}
