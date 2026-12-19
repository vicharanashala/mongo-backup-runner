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
# Used by the email: where this run's log starts, and what it is doing.
LOG_START=$(cat "$LOG" 2>/dev/null | wc -l)
STARTED_IST=$(TZ=IST-5:30 date +'%d %b %Y, %I:%M %p IST')
STEP="dumping the database"
FILE_SIZE=""
log() { echo "$(date -u +%FT%TZ) $*" | tee -a "$LOG" >&2; }

# --- Email body (tables and inline styles, which mail clients render reliably) ---
html_escape() { jq -Rrs '@html'; }

email_row() {
  printf '<tr><td style="padding:10px 0;border-bottom:1px solid #eef0f3;color:#6b7280;width:130px;">%s</td><td style="padding:10px 0;border-bottom:1px solid #eef0f3;color:#111827;font-weight:600;word-break:break-all;">%s</td></tr>' \
    "$1" "$(printf '%s' "$2" | html_escape)"
}

build_email() {
  local exit_code=$1
  local color="#15803d" tint="#f0fdf4" title="Backup completed" summary="The database was backed up and uploaded to Backblaze B2."
  if [ "$exit_code" -ne 0 ]; then
    color="#b91c1c" tint="#fef2f2" title="Backup failed"
    summary="The run stopped while $STEP (exit code $exit_code). Check the log below."
  fi

  local rows
  rows=$(
    email_row "Started" "$STARTED_IST"
    email_row "Duration" "$((SECONDS / 60))m $((SECONDS % 60))s"
    email_row "File" "${ARCHIVE_NAME:-not created}"
    email_row "Size" "${FILE_SIZE:-not available}"
    email_row "Bucket" "$B2_BUCKET"
  )

  cat <<HTML
<div style="background:#f3f4f6;padding:24px 12px;font-family:Arial,Helvetica,sans-serif;">
<table role="presentation" align="center" width="100%" cellpadding="0" cellspacing="0" style="max-width:600px;margin:0 auto;background:#ffffff;border:1px solid #e5e7eb;border-radius:8px;border-collapse:separate;">
<tr><td style="padding:24px 28px;background:$tint;border-top:4px solid $color;border-radius:8px 8px 0 0;">
<div style="font-size:12px;letter-spacing:1px;color:#6b7280;">MONGODB BACKUP</div>
<div style="font-size:22px;font-weight:700;color:$color;padding-top:6px;">$title</div>
<div style="font-size:14px;color:#374151;padding-top:6px;">$summary</div>
</td></tr>
<tr><td style="padding:12px 28px;"><table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="font-size:14px;">$rows</table></td></tr>
<tr><td style="padding:8px 28px 24px;">
<div style="font-size:13px;font-weight:700;color:#374151;padding-bottom:8px;">Run log (UTC)</div>
<pre style="margin:0;padding:14px;background:#111827;color:#e5e7eb;border-radius:6px;font-family:Menlo,Consolas,monospace;font-size:11px;line-height:1.6;white-space:pre-wrap;word-break:break-all;">$(tail -n "+$((LOG_START + 1))" "$LOG" | tail -n 20 | html_escape)</pre>
</td></tr>
</table>
<div style="text-align:center;font-size:12px;color:#9ca3af;padding-top:14px;">Automated message from mongo-backup-runner</div>
</div>
HTML
}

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

  local subject content body_json resp recipients
  subject="MongoDB backup $status - $(date -u +%F)"
  content=$(build_email "$exit_code")
  # ALERT_EMAIL_TO may hold several addresses separated by commas.
  recipients=$(printf '%s' "$ALERT_EMAIL_TO" | tr -d ' "' | tr -s ',' | sed 's/^,//; s/,$//')

  body_json=$(jq -n \
    --arg from "$ALERT_EMAIL_FROM" \
    --arg to "$recipients" \
    --arg subject "$subject" \
    --arg content "$content" \
    '{fromAddress:$from, toAddress:$to, subject:$subject, content:$content, mailFormat:"html"}')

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

STEP="uploading to Backblaze B2"
FILE_SIZE=$(du -h "$ARCHIVE" | cut -f1)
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
  STEP="cleaning up old local backups"
else
  log "ERROR: upload to B2 failed (see rclone messages in $LOG)"
  exit 4
fi

log "Pruning local backups older than ${RETENTION_DAYS}d"
find "$BACKUP_DIR" -maxdepth 1 -name 'mongo-*.archive.gz' -mtime "+${RETENTION_DAYS}" -print -delete | tee -a "$LOG" || true

# Remote retention is handled by the bucket's lifecycle rule, not by this script.

log "=== backup run complete ==="
