#!/usr/bin/env bash
# MongoDB -> Zoho WorkDrive daily backup (no encryption layer).
# Runs inside the mongo-backup-runner container on ANNAM 1.
set -euo pipefail

: "${MONGO_BACKUP_URI:?MONGO_BACKUP_URI not set}"
: "${ZOHO_ACCOUNTS_DOMAIN:?ZOHO_ACCOUNTS_DOMAIN not set}"
: "${ZOHO_API_DOMAIN:?ZOHO_API_DOMAIN not set}"
: "${ZOHO_CLIENT_ID:?ZOHO_CLIENT_ID not set}"
: "${ZOHO_CLIENT_SECRET:?ZOHO_CLIENT_SECRET not set}"
: "${ZOHO_REFRESH_TOKEN:?ZOHO_REFRESH_TOKEN not set}"
: "${ZOHO_FOLDER_ID:?ZOHO_FOLDER_ID not set}"
RETENTION_DAYS="${RETENTION_DAYS:-14}"

BACKUP_DIR=/backups
TS=$(date -u +%Y%m%dT%H%M%SZ)
ARCHIVE="$BACKUP_DIR/mongo-$TS.archive.gz"
LOG="$BACKUP_DIR/backup.log"
MAX_UPLOAD_BYTES=262144000   # 250MB - Zoho WorkDrive's single-call upload limit

mkdir -p "$BACKUP_DIR"
log() { echo "$(date -u +%FT%TZ) $*" | tee -a "$LOG" >&2; }

log "=== backup run start ==="

log "Running mongodump -> $ARCHIVE"
mongodump --uri="$MONGO_BACKUP_URI" --archive="$ARCHIVE" --gzip
log "mongodump complete ($(du -h "$ARCHIVE" | cut -f1))"

SIZE_BYTES=$(stat -c%s "$ARCHIVE")
if [ "$SIZE_BYTES" -gt "$MAX_UPLOAD_BYTES" ]; then
  log "ERROR: archive is $((SIZE_BYTES / 1024 / 1024))MB, over WorkDrive's 250MB single-upload limit."
  log "This script does not implement WorkDrive's chunked-upload API yet. Leaving file in $BACKUP_DIR for manual handling."
  exit 2
fi

log "Requesting Zoho access token"
TOKEN_RESP=$(curl -sS -X POST "$ZOHO_ACCOUNTS_DOMAIN/oauth/v2/token" \
  --data-urlencode "grant_type=refresh_token" \
  --data-urlencode "client_id=$ZOHO_CLIENT_ID" \
  --data-urlencode "client_secret=$ZOHO_CLIENT_SECRET" \
  --data-urlencode "refresh_token=$ZOHO_REFRESH_TOKEN")
ACCESS_TOKEN=$(echo "$TOKEN_RESP" | jq -r '.access_token // empty')

if [ -z "$ACCESS_TOKEN" ]; then
  log "ERROR: failed to obtain Zoho access token. Response: $TOKEN_RESP"
  exit 3
fi

log "Uploading $ARCHIVE to WorkDrive folder $ZOHO_FOLDER_ID"
UPLOAD_RESP=$(curl -sS -X POST "$ZOHO_API_DOMAIN/workdrive/api/v1/upload" \
  -H "Authorization: Zoho-oauthtoken $ACCESS_TOKEN" \
  -F "parent_id=$ZOHO_FOLDER_ID" \
  -F "override-name-exist=true" \
  -F "content=@$ARCHIVE")

if echo "$UPLOAD_RESP" | jq -e '.data' >/dev/null 2>&1; then
  log "Upload OK"
else
  log "ERROR: upload failed. Response: $UPLOAD_RESP"
  exit 4
fi

log "Pruning local backups older than ${RETENTION_DAYS}d"
find "$BACKUP_DIR" -maxdepth 1 -name 'mongo-*.archive.gz' -mtime "+${RETENTION_DAYS}" -print -delete | tee -a "$LOG" || true

# NOTE: remote (WorkDrive) pruning is intentionally NOT automated in this version.
# Prune old files in the WorkDrive folder manually, or ask to add this once
# restoration is enabled and tested end-to-end.

log "=== backup run complete ==="
