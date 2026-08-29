# Scheduling the daily 09:00 IST run

Nothing here is applied automatically. Pick whichever matches how the SEBI /
NSE / BSE scrapers already run and wire the IFSCA job the same way.

## The cron expression

    09:00 IST  ==  03:30 UTC

India has no daylight saving, so the +05:30 offset is fixed year-round and the
expression never needs seasonal adjustment.

| Scheduler | Expression |
|---|---|
| EventBridge Scheduler / Rules | `cron(30 3 * * ? *)` |
| EventBridge with a timezone (Scheduler only) | `cron(0 9 * * ? *)` with `ScheduleExpressionTimezone: Asia/Kolkata` |
| Plain unix cron / ECS | `30 3 * * *` (host in UTC) or `0 9 * * *` (host in IST) |

Prefer the Scheduler + `Asia/Kolkata` form if you are on EventBridge Scheduler:
it states the intent in the timezone the business actually works in.

## Lambda sizing

- Handler: `lambda_handler.handler`
- Timeout: **900 s** (the full run downloads ~635 PDFs on a cold start; steady
  state is far quicker because S3 objects that already exist are not re-uploaded,
  but text extraction still runs on every downloaded file)
- Memory: 1536 MB (pdfminer is CPU-bound; more memory buys more CPU)
- Ephemeral storage: default 512 MB is enough — PDFs are held in memory one at
  a time, not written to /tmp

If the first backfill exceeds 900 s, run it once from the CLI
(`python run_ifsca.py --s3-bucket ... --write-db`) and let Lambda handle only
the daily deltas.

## IAM

The execution role needs:
- `s3:PutObject`, `s3:HeadObject` on `arn:aws:s3:::<bucket>/regulatory-sources/ifsca/*`
- VPC access + security group reaching RDS, if `IFSCA_WRITE_DB=true`
- `secretsmanager:GetSecretValue` if the DB password comes from Secrets Manager

## Failure alerting

`handler()` raises on any section-level error, so the invocation is recorded as
a failure. Alarm on `Errors > 0` for the function, and separately on the
`warnings` count in the logged summary — warnings are where "site says 404
entries, we captured 390" shows up, and that is the failure mode that matters
most: a silent partial scrape looks like a quiet day.
