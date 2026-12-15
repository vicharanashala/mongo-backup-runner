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
| `ZOHO_CLIENT_ID` | Self Client ID from the Zoho API Console |
| `ZOHO_CLIENT_SECRET` | Self Client secret from the Zoho API Console |
| `ZOHO_REFRESH_TOKEN` | Long-lived refresh token (see Zoho setup below) |
| `ZOHO_FOLDER_ID` | Target WorkDrive folder ID (from the folder's URL) |
| `RETENTION_DAYS` | Days to keep local archives before pruning (default: `14`) |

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

## Limitations

- Uploads are unencrypted — anyone with access to the WorkDrive folder can read the archive directly.
- Archives over 250MB fail (WorkDrive's single-call upload limit); chunked upload is not implemented.
- Remote (WorkDrive) pruning is not automated — only the local copy is pruned after `RETENTION_DAYS`.
- Restore tooling is out of scope for this repo.
