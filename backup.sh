#!/usr/bin/env bash
# MongoDB -> Backblaze B2 daily backup (no encryption layer), with email notification.
# Runs inside the mongo-backup-runner container on ANNAM 1.
set -euo pipefail

: "${MONGO_BACKUP_URI:?MONGO_BACKUP_URI not set}"
: "${B2_KEY_ID:?B2_KEY_ID not set}"
: "${B2_APPLICATION_KEY:?B2_APPLICATION_KEY not set}"
: "${B2_BUCKET:?B2_BUCKET not set}"
: "${B2_ENDPOINT:?B2_ENDPOINT not set}"
RETENTION_DAYS="${RETENTION_DAYS:-14}"

BACKUP_DIR=/backups
TS=$(date -u +%Y%m%dT%H%M%SZ)
ARCHIVE="$BACKUP_DIR/mongo-$TS.archive.gz"
ARCHIVE_NAME=$(basename "$ARCHIVE")
LOG="$BACKUP_DIR/backup.log"

mkdir -p "$BACKUP_DIR"
log() { echo "$(date -u +%FT%TZ) $*" | tee -a "$LOG" >&2; }

# --- Email notification via Zoho Mail REST API (HTTPS, not SMTP) ---
# DigitalOcean blocks outbound SMTP on ports 25/465/587 on all Droplets by
# default, so this uses Zoho Mail's HTTPS send-email API instead of SMTP.
# Optional: only runs if ZOHO_MAIL_REFRESH_TOKEN is set in .env.
notify() {
  local exit_code=$1
  local status="SUCCESS"
  [ "$exit_code" -ne 0 ] && status="FAILURE (exit $exit_code)"

  if [ -z "${ZOHO_MAIL_REFRESH_TOKEN:-}" ]; then
    log "Zoho Mail not configured (ZOHO_MAIL_REFRESH_TOKEN unset) - skipping email notification"
    return
  fi

  local mail_token_resp mail_access_token
  mail_token_resp=$(curl -sS -X POST "$ZOHO_ACCOUNTS_DOMAIN/oauth/v2/token" \
    --data-urlencode "grant_type=refresh_token" \
    --data-urlencode "client_id=$ZOHO_CLIENT_ID" \
    --data-urlencode "client_secret=$ZOHO_CLIENT_SECRET" \
    --data-urlencode "refresh_token=$ZOHO_MAIL_REFRESH_TOKEN")
  mail_access_token=$(echo "$mail_token_resp" | jq -r '.access_token // empty')

  if [ -z "$mail_access_token" ]; then
    log "WARNING: failed to get Zoho Mail access token, skipping notification. Response: $mail_token_resp"
    return
  fi

  local subject content body_json resp
  subject="MongoDB backup $status - $(date -u +%F)"
  content=$(printf 'Backup status: %s\nRun started (UTC): %s\n\nLast log lines:\n%s\n' \
    "$status" "$TS" "$(tail -n 30 "$LOG" 2>/dev/null)")

  body_json=$(jq -n \
    --arg from "$ALERT_EMAIL_FROM" \
    --arg to "$ALERT_EMAIL_TO" \
    --arg subject "$subject" \
    --arg content "$content" \
    '{fromAddress:$from, toAddress:$to, subject:$subject, content:$content}')

  resp=$(curl -sS -X POST "$ZOHO_MAIL_API_DOMAIN/api/accounts/$ZOHO_MAIL_ACCOUNT_ID/messages" \
    -H "Accept: application/json" \
    -H "Content-Type: application/json" \
    -H "Authorization: Zoho-oauthtoken $mail_access_token" \
    -d "$body_json")

  if echo "$resp" | jq -e '.status.code == 200' >/dev/null 2>&1; then
    log "Notification email sent to ${ALERT_EMAIL_TO}"
  else
    log "WARNING: failed to send notification email. Response: $resp"
  fi
}
trap 'notify $?' EXIT

log "=== backup run start ==="

if [ "${REUSE_LATEST:-0}" = "1" ]; then
  # Testing aid: skip mongodump and upload the newest existing archive.
  ARCHIVE=$(ls -1t "$BACKUP_DIR"/mongo-*.archive.gz 2>/dev/null | head -n 1 || true)
  if [ -z "$ARCHIVE" ]; then
    log "ERROR: REUSE_LATEST=1 but no mongo-*.archive.gz found in $BACKUP_DIR"
    exit 5
  fi
  ARCHIVE_NAME=$(basename "$ARCHIVE")
  log "REUSE_LATEST=1: skipping mongodump, reusing $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"
else
  log "Running mongodump -> $ARCHIVE"
  mongodump --uri="$MONGO_BACKUP_URI" --archive="$ARCHIVE" --gzip
  log "mongodump complete ($(du -h "$ARCHIVE" | cut -f1))"
fi

log "Uploading $ARCHIVE to B2 bucket $B2_BUCKET"
# rclone splits large files into parts and retries failed ones. Credentials go
# through the environment so they don't appear in the process list.
# B2's S3-compatible API is used because the Debian rclone package is too old to
# sign in to the native B2 API with keys created by the current B2 CLI.
if RCLONE_CONFIG_B2_TYPE=s3 \
   RCLONE_CONFIG_B2_PROVIDER=Other \
   RCLONE_CONFIG_B2_ENDPOINT="$B2_ENDPOINT" \
   RCLONE_CONFIG_B2_ACCESS_KEY_ID="$B2_KEY_ID" \
   RCLONE_CONFIG_B2_SECRET_ACCESS_KEY="$B2_APPLICATION_KEY" \
   rclone copyto --s3-no-check-bucket "$ARCHIVE" "b2:$B2_BUCKET/$ARCHIVE_NAME" 2>>"$LOG"; then
  log "Upload OK"
else
  log "ERROR: upload to B2 failed (see rclone messages in $LOG)"
  exit 4
fi

log "Pruning local backups older than ${RETENTION_DAYS}d"
find "$BACKUP_DIR" -maxdepth 1 -name 'mongo-*.archive.gz' -mtime "+${RETENTION_DAYS}" -print -delete | tee -a "$LOG" || true

# Remote retention is handled by the bucket's lifecycle rule, not by this script.

log "=== backup run complete ==="
