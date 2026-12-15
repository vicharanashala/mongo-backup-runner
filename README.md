# MongoDB → ANNAM 1 → Zoho WorkDrive daily backup

Everything in this folder runs **on ANNAM 1**, never on Database VM. You run every step below yourself — I can't execute on either VM.

Note: this version uploads the backup **unencrypted**. Anyone with access to the WorkDrive folder can open the dump directly. Say the word if you want an encryption layer added back later.

## 0. Prerequisites check (do this before scheduling anything)

From ANNAM 1, confirm you can actually reach Database VM's Mongo over Tailscale:
```bash
tailscale status   # confirm both boxes are on the tailnet and note Database VM's tailscale IP
```

## 1. Create a read-only backup user on Database VM

**Run this on Database VM yourself** (I can't — that VM's operations are policy-disabled for me):
```bash
mongosh --host localhost --port 27017 -u <your-admin-user> -p --authenticationDatabase admin
```
Then inside the shell:
```js
use admin
db.createUser({
  user: "backupuser",
  pwd: passwordPrompt(),          // you'll be prompted; pick a strong password
  roles: [ { role: "backup", db: "admin" } ]
})
```
The built-in `backup` role is read-only and scoped exactly for `mongodump` across all databases — it cannot write or drop anything.

Verify the user can only read, e.g. from ANNAM 1:
```bash
mongosh "mongodb://backupuser:<password>@<database-vm-tailscale-ip>:27017/?authSource=admin" --eval "db.getSiblingDB('test').foo.insertOne({x:1})"
# should fail with an authorization error
```

## 2. Fill in secrets on ANNAM 1

```bash
scp -r mongo-backup/ root@<annam-1>:/root/mongo-backup
ssh root@<annam-1>
cd /root/mongo-backup
cp .env.example .env
chmod 600 .env
vi .env   # fill in MONGO_BACKUP_URI and the Zoho values you already generated
```
Do not paste the contents of `.env` back into chat.

## 3. Build and test manually (before trusting the schedule)

```bash
cd /root/mongo-backup
docker compose build
docker compose run --rm mongo-backup-runner
```
Confirm:
- `backups/backup.log` shows `=== backup run complete ===`
- a new file shows up in the Zoho WorkDrive folder you configured

## 4. Schedule it (03:00 IST = 21:30 UTC daily)

```bash
crontab -e
```
Add:
```
30 21 * * * cd /root/mongo-backup && /usr/bin/docker compose run --rm mongo-backup-runner >> /root/mongo-backup/cron.log 2>&1
```

## Known limitations (by design, for now)

- **No encryption.** The dump is uploaded as a plain `.gz` archive — readable to anyone with access to the WorkDrive folder. Flagged once; proceeding since that's what was asked. Can be added back as a toggle later.
- **Files over 250MB** will fail to upload — WorkDrive's simple upload endpoint caps at 250MB per call. The script detects this and exits with an error instead of silently failing; a chunked-upload implementation is a follow-up if the dump grows past that.
- **Remote (WorkDrive) pruning is not automated.** Only the local copy on ANNAM 1 is auto-pruned after `RETENTION_DAYS`. Prune the WorkDrive folder manually for now.
- **Restoration remains disabled** — this pipeline only produces and ships backups; nothing here restores them.
