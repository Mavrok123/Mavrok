import { HttpError } from '../lib/httpError.js';

export function errorHandler(err, req, res, _next) {
  if (err instanceof HttpError) {
    return res.status(err.statusCode).json({ error: err.message, details: err.details });
  }

  if (err?.name === 'ZodError') {
    return res.status(400).json({ error: 'Invalid input', details: err.issues });
  }

  // Postgres unique_violation from a CHECK/UNIQUE constraint (e.g. duplicate email).
  if (err?.code === '23505') {
    return res.status(409).json({ error: 'Already exists' });
  }

  console.error(err);
  res.status(500).json({ error: 'Internal server error' });
}
