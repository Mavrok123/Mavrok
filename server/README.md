# Mavrok API

Node.js/Express API for the Administrator / Client / Employee compliance portals, built directly against `mavrok_compliance_schema_v4.sql`.

## Setup (local only — never point this at a production database)

```bash
cd server
npm install
cp .env.example .env
```

Create a local Postgres database and a **non-superuser** role for the API to connect as:

```sql
CREATE ROLE mavrok LOGIN PASSWORD 'mavrok';
CREATE DATABASE mavrok_dev OWNER mavrok;
```

This matters, not just as a nicety: the schema's row-level security policies are what
keep one client firm from seeing another's data, and Postgres exempts **superusers**
from RLS unconditionally, no matter what the policies say. If `DATABASE_URL` in `.env`
points at a superuser role (e.g. the default `postgres` role), every RLS policy in
the schema silently does nothing.

Fill in `.env` (`DATABASE_URL`, and generate real secrets for `JWT_ACCESS_SECRET` /
`JWT_REFRESH_SECRET` — `node -e "console.log(require('crypto').randomBytes(48).toString('hex'))"`),
then load the schema and start the API:

```bash
npm run migrate   # one-shot: applies mavrok_compliance_schema_v4.sql to a fresh DB
npm run dev
```

## What's implemented

- **Auth** (`/auth`) — the full signup flow from the demo screens: `signup/start`
  (email → OTP), `signup/verify` (OTP → email confirmed), `signup/complete`
  (profile + password → firm created as `pending_verify` + user logged in);
  plus `login`, `refresh` (rotating refresh tokens via `user_sessions`), `logout`,
  `password/forgot` + `password/reset`, and `me`.
- **Portals** (`GET /portals/me`) — queries `user_effective_portals` for the
  "choose your portal" screen.
- **Firms** (`/firms`) — administrators see every firm, everyone else only
  firms they belong to; `POST /firms/:id/verify` is the Onboarding-desk approval
  that moves a firm out of `pending_verify`.
- **Tasks** (`/tasks`) — "My tasks", task detail with comments and extension
  requests, progress updates, adding a comment, requesting an extension.
- **Deadlines** (`GET /deadlines`) — reads `deadline_dashboard`.
- **Circulars** (`GET /circulars`) — reads the `circulars` catalog (filters:
  `regulatorCode`, `dept`, `fromDate`/`toDate`, `q`, `limit`), newest first.
  Just browsing the global catalog — review/save/forward are still unbuilt (see below).

Every authenticated route runs its DB work inside `withTransaction(userId, fn)`
(`src/db/withTransaction.js`), which sets `app.user_id` for that transaction so
the schema's RLS policies and `user_has_permission()`-style helper functions see
the right caller. New modules should follow that same pattern rather than
querying the pool directly.

## The NSE circular ingestion worker

`src/modules/circulars/` also has a scheduled job that polls NSE's public
circulars API and writes into `circulars` via `circular_ingestion_runs`,
exactly what this section used to describe as unbuilt:

- `npm run seed` — one-shot, idempotent: seeds the `regulators` row for NSE
  and its `circular_sources` row (`config->>'provider' = 'nse'`).
- `npm run ingest:circulars` — one-shot run (`run_type='manual'`).
- `npm run ingest:circulars:watch` — long-running process, polls on
  `NSE_INGEST_CRON` (default every 15 minutes, see `.env.example`), fires once
  immediately on startup. Run this as its own process, separate from `npm run dev`.

`circular_sources`/`circular_ingestion_runs`/`circulars` carry **no RLS** (only
`sections`, `section_members`, `tasks`, `deadlines`, `firm_circulars`,
`firm_events`, `audit_logs` do) — they're global/platform tables, not
firm-scoped — so the job talks to the pool directly instead of going through
`withTransaction`, and doesn't need a service-account user. Automatic intake
leaves `circulars.created_by_user_id` NULL by design (that column is for manual
entries). Dedup is keyed on `circulars_source_external_uq (source_id,
external_source_key)`, using NSE's filename as the external key.

NSE's API (`https://www.nseindia.com/api/circulars`) rejects bare requests —
`src/modules/circulars/nseClient.js` first fetches the circulars page like a
browser to pick up cookies, then replays them against the API with a matching
Referer. If NSE ever serves a bot-block page instead of JSON, the client
refreshes cookies once and retries before giving up.

## Deliberately not built yet

- **Sections, circular review/save/forward, notifications, deadline
  rules, audit-log reading** — same module pattern as `tasks`/`firms`, just not
  written yet.
- **Real email delivery** — OTPs are currently only `console.log`'d in
  non-production (`src/modules/auth/auth.service.js`, `sendOtpEmail`). Swap in
  a real provider before this goes anywhere near real users.
- **The "Quick Entry" no-password buttons** from the demo were intentionally
  left out — they're a demo convenience, not something a real auth system
  should offer.
