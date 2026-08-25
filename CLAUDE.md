# Project rules

## Environment / database
- Never connect to or run migrations/queries against the live AWS production database. Local development only.
- Database connection strings and AWS credentials belong in `.env` (or `.env.local`), which is gitignored — never hardcode them in source, never commit them.
- If a task seems to require touching production data (e.g. "check what's in prod", "fix a prod record"), stop and ask the user how they want to do it instead of connecting directly.
