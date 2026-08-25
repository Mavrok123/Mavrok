import cron from 'node-cron';
import { config } from '../config.js';
import { runNseIngestion } from '../modules/circulars/circularIngestion.service.js';

async function tick() {
  try {
    const summary = await runNseIngestion({ runType: 'scheduled' });
    console.log(`[${new Date().toISOString()}] NSE ingestion:`, summary);
  } catch (err) {
    console.error(`[${new Date().toISOString()}] NSE ingestion failed:`, err.message);
  }
}

console.log(`NSE circular ingestion scheduler starting (schedule: "${config.nseIngestCron}")`);
tick(); // populate immediately on startup rather than waiting for the first tick
cron.schedule(config.nseIngestCron, tick);
