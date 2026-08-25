import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import pg from 'pg';
import { config } from '../config.js';

// Bootstraps a FRESH, empty local database from the hand-written schema file.
// This is a one-shot loader, not a migration tool — running it twice against a
// database that already has these tables will fail on the first CREATE TABLE.
// Once the schema needs to evolve, switch to a real migration tool
// (e.g. node-pg-migrate) rather than re-running this file.
const schemaPath = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  '../../../mavrok_compliance_schema_v4.sql'
);

async function migrate() {
  const sql = readFileSync(schemaPath, 'utf8');
  const client = new pg.Client({ connectionString: config.databaseUrl });
  await client.connect();
  try {
    console.log(`Applying ${schemaPath} to ${config.databaseUrl.replace(/:[^:@]*@/, ':***@')}`);
    await client.query(sql);
    console.log('Schema applied.');
  } finally {
    await client.end();
  }
}

migrate().catch((err) => {
  console.error('Migration failed:', err.message);
  process.exit(1);
});
