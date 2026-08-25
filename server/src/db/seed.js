import { pool } from './pool.js';

// One-shot, idempotent seed of the NSE regulator + its circular_sources row.
// Safe to re-run — both inserts are no-ops if the rows already exist.
async function seed() {
  const client = await pool.connect();
  try {
    await client.query('BEGIN');

    const {
      rows: [regulator]
    } = await client.query(
      `INSERT INTO regulators (code, name, country_code, jurisdiction, website_url)
       VALUES ('NSE', 'National Stock Exchange of India', 'IN', 'India', 'https://www.nseindia.com')
       ON CONFLICT (code) DO UPDATE SET name = EXCLUDED.name
       RETURNING id`
    );

    await client.query(
      `INSERT INTO circular_sources (regulator_id, name, source_type, base_url, config)
       SELECT $1, 'NSE Exchange Communication - Circulars', 'website',
              'https://www.nseindia.com/resources/exchange-communication-circulars',
              '{"provider":"nse","apiUrl":"https://www.nseindia.com/api/circulars"}'::jsonb
       WHERE NOT EXISTS (SELECT 1 FROM circular_sources WHERE config->>'provider' = 'nse')`,
      [regulator.id]
    );

    await client.query('COMMIT');
    console.log('Seeded NSE regulator + circular_sources row.');
  } catch (err) {
    await client.query('ROLLBACK').catch(() => {});
    throw err;
  } finally {
    client.release();
  }
}

seed()
  .then(() => process.exit(0))
  .catch((err) => {
    console.error('Seed failed:', err.message);
    process.exit(1);
  });
