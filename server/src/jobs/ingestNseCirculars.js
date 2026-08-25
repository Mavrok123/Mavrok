import { runNseIngestion } from '../modules/circulars/circularIngestion.service.js';

runNseIngestion({ runType: 'manual' })
  .then((summary) => {
    console.log('NSE ingestion run complete:', summary);
    process.exit(summary.status === 'failed' ? 1 : 0);
  })
  .catch((err) => {
    console.error('NSE ingestion run failed:', err.message);
    process.exit(1);
  });
