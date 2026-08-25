import { pool } from '../../db/pool.js';
import { config } from '../../config.js';
import { fetchNseCirculars } from './nseClient.js';
import { mapNseCircular } from './circulars.mapper.js';

const UNIQUE_VIOLATION = '23505';

// `circular_sources`/`circular_ingestion_runs`/`circulars` carry no RLS (unlike
// the firm-scoped tables), so this job talks to the pool directly instead of
// going through withTransaction — there's no app.user_id for policies to check,
// and automatic intake deliberately leaves created_by_user_id NULL.
async function loadNseSource(client) {
  const { rows } = await client.query(
    `SELECT * FROM circular_sources WHERE config->>'provider' = 'nse' AND is_active = true LIMIT 1`
  );
  if (rows.length === 0) {
    throw new Error('No active NSE circular_sources row found — run `npm run seed` first.');
  }
  return rows[0];
}

function upsertCircular(client, mapped) {
  return client.query(
    `INSERT INTO circulars (
       regulator_id, circular_number, title, circular_type, issue_date,
       source_url, source_id, intake_method, external_source_key, metadata
     )
     VALUES ($1, $2, $3, $4, $5, $6, $7, 'automatic', $8, $9)
     ON CONFLICT (source_id, external_source_key) WHERE external_source_key IS NOT NULL
     DO UPDATE SET
       title = EXCLUDED.title,
       circular_number = EXCLUDED.circular_number,
       circular_type = EXCLUDED.circular_type,
       issue_date = EXCLUDED.issue_date,
       source_url = EXCLUDED.source_url,
       metadata = EXCLUDED.metadata,
       updated_at = now()
     RETURNING (xmax = 0) AS inserted`,
    [
      mapped.regulatorId,
      mapped.circularNumber,
      mapped.title,
      mapped.circularType,
      mapped.issueDate,
      mapped.sourceUrl,
      mapped.sourceId,
      mapped.externalSourceKey,
      mapped.metadata
    ]
  );
}

export async function runNseIngestion({ runType = 'scheduled' } = {}) {
  const client = await pool.connect();
  let runId;
  try {
    const source = await loadNseSource(client);

    const toDate = new Date();
    const fromDate = source.last_checked_at
      ? new Date(new Date(source.last_checked_at).getTime() - 24 * 60 * 60 * 1000) // 1-day overlap
      : new Date(toDate.getTime() - config.nseIngestLookbackDays * 24 * 60 * 60 * 1000);

    const {
      rows: [run]
    } = await client.query(
      `INSERT INTO circular_ingestion_runs (source_id, run_type, status) VALUES ($1, $2, 'running') RETURNING id`,
      [source.id, runType]
    );
    runId = run.id;

    let items = [];
    let itemsCreated = 0;
    let itemsUpdated = 0;
    const rowErrors = [];

    try {
      items = await fetchNseCirculars({ fromDate, toDate });

      for (const item of items) {
        const mapped = mapNseCircular(item, { regulatorId: source.regulator_id, sourceId: source.id });
        try {
          const { rows } = await upsertCircular(client, mapped);
          if (rows[0].inserted) itemsCreated += 1;
          else itemsUpdated += 1;
        } catch (err) {
          if (err.code !== UNIQUE_VIOLATION) throw err;
          rowErrors.push(`${mapped.externalSourceKey}: ${err.message}`);
        }
      }
    } catch (err) {
      await client.query(
        `UPDATE circular_ingestion_runs
         SET status = 'failed', items_found = $2, items_created = $3, items_updated = $4,
             error_message = $5, finished_at = now()
         WHERE id = $1`,
        [runId, items.length, itemsCreated, itemsUpdated, err.message]
      );
      throw err;
    }

    const status = rowErrors.length > 0 ? 'partial' : 'succeeded';
    await client.query(
      `UPDATE circular_ingestion_runs
       SET status = $2, items_found = $3, items_created = $4, items_updated = $5,
           error_message = $6, finished_at = now()
       WHERE id = $1`,
      [runId, status, items.length, itemsCreated, itemsUpdated, rowErrors.length ? rowErrors.join('; ') : null]
    );
    await client.query(`UPDATE circular_sources SET last_checked_at = now(), updated_at = now() WHERE id = $1`, [
      source.id
    ]);

    return { runId, status, itemsFound: items.length, itemsCreated, itemsUpdated, rowErrors };
  } finally {
    client.release();
  }
}
