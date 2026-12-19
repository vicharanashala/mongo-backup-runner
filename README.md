# mongo-backup-runner

Daily MongoDB backup job: dumps the database, uploads it to Backblaze B2, and prunes old local copies. Runs as a one-shot Docker container, triggered by cron.

## Architecture

```
Database VM (mongod)
      │  mongodump over Tailscale
      ▼
mongo-backup-runner (container)
      │  1. mongodump --archive --gzip
      │  2. upload archive to Backblaze B2 (rclone)
      │  3. prune local archives older than RETENTION_DAYS
      ▼
Backblaze B2 (private bucket)
```

The container is built and run on the host that has network access to the database (e.g. ANNAM 1), not on the database host itself.

## Prerequisites

- Docker + Docker Compose on the host that will run this job
- Network reachability to the MongoDB instance (e.g. via Tailscale)
- A MongoDB user with the built-in `backup` role (read-only, scoped for `mongodump`)
- A private Backblaze B2 bucket and an application key for it (see [B2 setup](#backblaze-b2-setup))

## Setup

### 1. Create a read-only MongoDB backup user

Run against the MongoDB instance:
```js
use admin
db.createUser({
  user: "backupuser",
  pwd: passwordPrompt(),
  roles: [ { role: "backup", db: "admin" } ]
})
```

Verify the user is read-only:
```bash
mongosh "mongodb://backupuser:<password>@<db-host>:27017/?authSource=admin" \
  --eval "db.getSiblingDB('test').foo.insertOne({x:1})"
# expected: authorization error
```

### 2. Configure environment

```bash
cp .env.example .env
chmod 600 .env
```
Fill in the values described in [Configuration](#configuration). Never commit `.env`.

### 3. Build and run once (verification)

```bash
docker compose build
docker compose run --rm mongo-backup-runner
```
Check `backups/backup.log` for `=== backup run complete ===`, and confirm the archive appears in the B2 bucket.

### 4. Schedule

Add to crontab (example: 03:00 IST = 21:30 UTC daily):
```
30 21 * * * cd /root/mongo-backup && /usr/bin/docker compose run --rm mongo-backup-runner >> /root/mongo-backup/cron.log 2>&1
```

## Configuration

| Variable | Description |
|---|---|
| `MONGO_BACKUP_URI` | Full Mongo connection string for the read-only backup user |
| `B2_KEY_ID` | Application key ID |
| `B2_APPLICATION_KEY` | Application key secret |
| `B2_BUCKET` | Destination bucket name |
| `B2_ENDPOINT` | S3 endpoint shown on the bucket page |
| `RETENTION_DAYS` | Days to keep local archives before pruning (default: `14`) |
| `ZOHO_ACCOUNTS_DOMAIN` | Zoho accounts domain, e.g. `https://accounts.zoho.in` (email only) |
| `ZOHO_CLIENT_ID` | Zoho Self Client ID (email only) |
| `ZOHO_CLIENT_SECRET` | Zoho Self Client secret (email only) |
| `ZOHO_MAIL_API_DOMAIN` | Zoho Mail API domain for your data center, e.g. `https://mail.zoho.in` |
| `ZOHO_MAIL_REFRESH_TOKEN` | Refresh token scoped with `ZohoMail.messages.CREATE` (optional — omit to disable email notifications) |
| `ZOHO_MAIL_ACCOUNT_ID` | Numeric Zoho Mail account ID the email is sent from |
| `ALERT_EMAIL_FROM` | Sender address (must belong to the authenticated Zoho Mail account) |
| `ALERT_EMAIL_TO` | Recipient addresses for success/failure notifications, comma-separated |

## Backblaze B2 setup

1. Create a **private** bucket with default encryption and Object Lock enabled.
2. In the bucket's Object Lock settings, set default retention to Governance, 14 days.
3. In Lifecycle Settings, add a custom rule: hide files 30 days after upload, delete them 1 day after hiding.
4. Create an application key limited to the bucket, using the [B2 command-line tool](https://www.backblaze.com/docs/cloud-storage-command-line-tools):
   ```bash
   b2 account authorize
   b2 key create --bucket <bucket-name> mongo-backup-runner listBuckets,listFiles,readFiles,writeFiles
   ```

## Email notifications (optional)

Sent via Zoho Mail's HTTPS REST API, not SMTP — DigitalOcean (and most cloud providers) block outbound SMTP ports 25/465/587 on Droplets by default, so a direct SMTP relay from the host will not work.

1. Create a Self Client at [api-console.zoho.com](https://api-console.zoho.com) and generate a new authorization code with scope `ZohoMail.messages.CREATE`, then exchange it for `ZOHO_MAIL_REFRESH_TOKEN`:
   ```bash
   curl -X POST "https://accounts.zoho.in/oauth/v2/token" \
     --data-urlencode "grant_type=authorization_code" \
     --data-urlencode "client_id=<CLIENT_ID>" \
     --data-urlencode "client_secret=<CLIENT_SECRET>" \
     --data-urlencode "code=<AUTH_CODE>"
   ```
2. Get your Zoho Mail account ID:
   ```bash
   curl -X GET "https://mail.zoho.in/api/accounts" \
     -H "Authorization: Zoho-oauthtoken <mail-scoped-access-token>"
   ```
   The response includes an `accountId` field — that's `ZOHO_MAIL_ACCOUNT_ID`.
3. Set `ALERT_EMAIL_FROM` / `ALERT_EMAIL_TO` and leave `ZOHO_MAIL_REFRESH_TOKEN` unset if you don't want notifications at all — the script skips the email step silently in that case.

## Upload path

`rclone copyto` uploads the archive through B2's S3-compatible API. Large files are split into parts, and failed parts are retried.

## Limitations

- Archives are encrypted at rest by Backblaze only, not by this script: anyone with account access or a valid key can read them.
- Remote retention depends on the bucket's lifecycle rule; `RETENTION_DAYS` only prunes local copies.
- Restore tooling is out of scope for this repo.
