# mongo-backup-runner

Daily MongoDB backup job: dumps the database, uploads it to Zoho WorkDrive, and prunes old local copies. Runs as a one-shot Docker container, triggered by cron.

## Architecture

```
Database VM (mongod)
      │  mongodump over Tailscale
      ▼
mongo-backup-runner (container)
      │  1. mongodump --archive --gzip
      │  2. upload archive to Zoho WorkDrive (OAuth refresh-token flow)
      │  3. prune local archives older than RETENTION_DAYS
      ▼
Zoho WorkDrive (target folder)
```

The container is built and run on the host that has network access to the database (e.g. ANNAM 1), not on the database host itself.

## Prerequisites

- Docker + Docker Compose on the host that will run this job
- Network reachability to the MongoDB instance (e.g. via Tailscale)
- A MongoDB user with the built-in `backup` role (read-only, scoped for `mongodump`)
- A Zoho API Self Client with `WorkDrive.files.CREATE` / `WorkDrive.files.READ` scopes, and a refresh token (see [Zoho setup](#zoho-workdrive-setup))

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
Check `backups/backup.log` for `=== backup run complete ===`, and confirm the archive appears in the configured Zoho WorkDrive folder.

### 4. Schedule

Add to crontab (example: 03:00 IST = 21:30 UTC daily):
```
30 21 * * * cd /root/mongo-backup && /usr/bin/docker compose run --rm mongo-backup-runner >> /root/mongo-backup/cron.log 2>&1
```

## Configuration

| Variable | Description |
|---|---|
| `MONGO_BACKUP_URI` | Full Mongo connection string for the read-only backup user |
| `ZOHO_ACCOUNTS_DOMAIN` | Zoho accounts domain for your data center, e.g. `https://accounts.zoho.in` |
| `ZOHO_API_DOMAIN` | Zoho API domain for your data center, e.g. `https://www.zohoapis.in` |
| `ZOHO_UPLOAD_DOMAIN` | Zoho upload-server domain for your data center, e.g. `https://upload.zoho.in` — used only for archives over 250MB |
| `ZOHO_CLIENT_ID` | Self Client ID from the Zoho API Console |
| `ZOHO_CLIENT_SECRET` | Self Client secret from the Zoho API Console |
| `ZOHO_REFRESH_TOKEN` | Long-lived refresh token (see Zoho setup below) |
| `ZOHO_FOLDER_ID` | Target WorkDrive folder ID (from the folder's URL) |
| `RETENTION_DAYS` | Days to keep local archives before pruning (default: `14`) |
| `ZOHO_MAIL_API_DOMAIN` | Zoho Mail API domain for your data center, e.g. `https://mail.zoho.in` |
| `ZOHO_MAIL_REFRESH_TOKEN` | Refresh token scoped with `ZohoMail.messages.CREATE` (optional — omit to disable email notifications) |
| `ZOHO_MAIL_ACCOUNT_ID` | Numeric Zoho Mail account ID the email is sent from |
| `ALERT_EMAIL_FROM` | Sender address (must belong to the authenticated Zoho Mail account) |
| `ALERT_EMAIL_TO` | Recipient address for success/failure notifications |

## Zoho WorkDrive setup

1. Create a Self Client at [api-console.zoho.com](https://api-console.zoho.com) → note the Client ID / Secret.
2. Generate Code tab → scopes `WorkDrive.files.CREATE,WorkDrive.files.READ` → generate an authorization code.
3. Exchange it for a refresh token:
   ```bash
   curl -X POST "https://accounts.zoho.in/oauth/v2/token" \
     --data-urlencode "grant_type=authorization_code" \
     --data-urlencode "client_id=<CLIENT_ID>" \
     --data-urlencode "client_secret=<CLIENT_SECRET>" \
     --data-urlencode "code=<AUTH_CODE>"
   ```
4. Create a destination folder in WorkDrive and copy its ID from the folder's URL.

## Email notifications (optional)

Sent via Zoho Mail's HTTPS REST API, not SMTP — DigitalOcean (and most cloud providers) block outbound SMTP ports 25/465/587 on Droplets by default, so a direct SMTP relay from the host will not work.

1. In the same Self Client (API Console), generate a new authorization code with scope `ZohoMail.messages.CREATE`, then exchange it the same way as the WorkDrive token (Step 3 above) to get a separate `ZOHO_MAIL_REFRESH_TOKEN`.
2. Get your Zoho Mail account ID:
   ```bash
   curl -X GET "https://mail.zoho.in/api/accounts" \
     -H "Authorization: Zoho-oauthtoken <mail-scoped-access-token>"
   ```
   The response includes an `accountId` field — that's `ZOHO_MAIL_ACCOUNT_ID`.
3. Set `ALERT_EMAIL_FROM` / `ALERT_EMAIL_TO` and leave `ZOHO_MAIL_REFRESH_TOKEN` unset if you don't want notifications at all — the script skips the email step silently in that case.

## Upload path

- Archives **≤250MB** go through WorkDrive's simple multipart `upload` endpoint.
- Archives **>250MB** go through WorkDrive's stream-upload endpoint (`.../stream/upload`), which auto-chunks server-side. Supports files up to 50GB depending on your WorkDrive edition.

## Limitations

- Uploads are unencrypted — anyone with access to the WorkDrive folder can read the archive directly.
- The stream-upload path is a single long-running request rather than a resumable chunked session — a network interruption mid-upload fails the whole upload rather than resuming. Acceptable for current data sizes; revisit with the full chunked-session API if uploads become unreliable.
- Remote (WorkDrive) pruning is not automated — only the local copy is pruned after `RETENTION_DAYS`.
- Restore tooling is out of scope for this repo.
