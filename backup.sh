#!/usr/bin/env bash
# MongoDB -> Zoho WorkDrive daily backup (no encryption layer), with email notification.
# Runs inside the mongo-backup-runner container on ANNAM 1.
set -euo pipefail

: "${MONGO_BACKUP_URI:?MONGO_BACKUP_URI not set}"
: "${ZOHO_ACCOUNTS_DOMAIN:?ZOHO_ACCOUNTS_DOMAIN not set}"
: "${ZOHO_API_DOMAIN:?ZOHO_API_DOMAIN not set}"
: "${ZOHO_UPLOAD_DOMAIN:?ZOHO_UPLOAD_DOMAIN not set}"
: "${ZOHO_CLIENT_ID:?ZOHO_CLIENT_ID not set}"
: "${ZOHO_CLIENT_SECRET:?ZOHO_CLIENT_SECRET not set}"
: "${ZOHO_REFRESH_TOKEN:?ZOHO_REFRESH_TOKEN not set}"
: "${ZOHO_FOLDER_ID:?ZOHO_FOLDER_ID not set}"
RETENTION_DAYS="${RETENTION_DAYS:-14}"

BACKUP_DIR=/backups
TS=$(date -u +%Y%m%dT%H%M%SZ)
ARCHIVE="$BACKUP_DIR/mongo-$TS.archive.gz"
ARCHIVE_NAME=$(basename "$ARCHIVE")
LOG="$BACKUP_DIR/backup.log"
SMALL_UPLOAD_LIMIT=262144000   # 250MB - simple upload endpoint's cap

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

log "Running mongodump -> $ARCHIVE"
mongodump --uri="$MONGO_BACKUP_URI" --archive="$ARCHIVE" --gzip
log "mongodump complete ($(du -h "$ARCHIVE" | cut -f1))"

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

SIZE_BYTES=$(stat -c%s "$ARCHIVE")

if [ "$SIZE_BYTES" -le "$SMALL_UPLOAD_LIMIT" ]; then
  # --- Simple upload (<=250MB) ---
  log "Uploading $ARCHIVE via simple upload endpoint"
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
else
  # --- Stream upload (>250MB, up to 50GB depending on WorkDrive edition) ---
  log "Archive is $((SIZE_BYTES / 1024 / 1024))MB, over the simple-upload cap. Using stream upload endpoint."
  FILENAME_ENCODED=$(printf '%s' "$ARCHIVE_NAME" | jq -sRr @uri)
  UPLOAD_ID=$(cat /proc/sys/kernel/random/uuid)
  RESPONSE_BODY="$BACKUP_DIR/last_upload_response.json"

  # -T streams the file from disk; --data-binary @file would buffer all 4.8GB+
  # in memory and fail outright on large archives.
  CURL_RC=0
  HTTP_CODE=$(curl -sS -o "$RESPONSE_BODY" -w '%{http_code}' \
    -X POST "$ZOHO_UPLOAD_DOMAIN/workdrive-api/v1/stream/upload" \
    -H "Authorization: Zoho-oauthtoken $ACCESS_TOKEN" \
    -H "x-filename: $FILENAME_ENCODED" \
    -H "x-parent_id: $ZOHO_FOLDER_ID" \
    -H "upload-id: $UPLOAD_ID" \
    -H "x-streammode: 1" \
    -H "Content-Type: application/octet-stream" \
    -T "$ARCHIVE" 2>>"$LOG") || CURL_RC=$?

  if [ "$CURL_RC" -ne 0 ]; then
    log "ERROR: curl failed during stream upload (curl exit $CURL_RC)"
    exit 4
  fi

  if [ "$HTTP_CODE" = "200" ]; then
    log "Upload OK (stream endpoint)"
  else
    log "ERROR: stream upload failed (HTTP $HTTP_CODE). Response: $(cat "$RESPONSE_BODY" 2>/dev/null)"
    exit 4
  fi
fi

log "Pruning local backups older than ${RETENTION_DAYS}d"
find "$BACKUP_DIR" -maxdepth 1 -name 'mongo-*.archive.gz' -mtime "+${RETENTION_DAYS}" -print -delete | tee -a "$LOG" || true

# NOTE: remote (WorkDrive) pruning is intentionally NOT automated in this version.
# Prune old files in the WorkDrive folder manually, or ask to add this once
# restoration is enabled and tested end-to-end.

log "=== backup run complete ==="
