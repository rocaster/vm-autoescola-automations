#!/bin/bash
# =============================================================================
# backup.sh - Daily encrypted backup for the VM Autoescola stack (Odoo + n8n + Evolution API)
#
# 1. Dumps every PostgreSQL database (Odoo, Evolution API...) with pg_dumpall
# 2. Packs the dump + the Docker project folder (including its .env) and
#    encrypts the archive with age BEFORE it touches the disk
# 3. Uploads the encrypted archive to Google Drive with rclone
# 4. Deletes remote backups older than RETENTION_DAYS and cleans up local files
#
# The archive holds students' personal data (LGPD) and the stack's secrets (.env),
# so it never leaves the server unencrypted. The server only holds the age PUBLIC
# key: a stolen Drive account or a copy of the server cannot read old backups.
#
# Setup (once):
#   On YOUR machine (not the server):  age-keygen -o backup-key.txt
#     -> keep backup-key.txt in your password manager (without it, backups can't be restored)
#     -> copy the "public key: age1..." line to the server:
#   On the server:  echo 'age1...' | sudo tee /opt/backup-recipients.txt
#                   sudo apt install age
#
# Cron (every day at 19:00):
#   0 19 * * * /bin/bash /opt/backup.sh >> /var/log/backup_autoescola.log 2>&1
#
# Restore:
#   rclone copy gdrive:Backups_Sistema/backup_sistema_YYYY-MM-DD.tar.gz.age .
#   age -d -i backup-key.txt backup_sistema_YYYY-MM-DD.tar.gz.age | tar -xzf -
#   docker exec -i vm-autoescola-db-1 psql -U odoo -d postgres < database.sql
#
# Requirements: docker, tar, age, rclone with a remote named "gdrive" (rclone config)
# =============================================================================

set -euo pipefail
umask 077  # dump and archive are readable only by the user running the backup

# ---- Settings (adjust to your environment) ----------------------------------
DB_CONTAINER="${DB_CONTAINER:-vm-autoescola-db-1}"          # PostgreSQL container name
DB_USER="${DB_USER:-odoo}"                                  # PostgreSQL superuser
PROJECT_DIR="${PROJECT_DIR:-/home/suporte/vm-autoescola}"   # Docker Compose project folder
AGE_RECIPIENTS="${AGE_RECIPIENTS:-/opt/backup-recipients.txt}" # age public key(s), one per line
RCLONE_DEST="${RCLONE_DEST:-gdrive:Backups_Sistema/}"       # rclone remote:folder
RETENTION_DAYS="${RETENTION_DAYS:-30}"                      # remote backups older than this are deleted

DATE=$(date +"%Y-%m-%d")
ARCHIVE_NAME="backup_sistema_$DATE.tar.gz.age"

log() { echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*"; }
fail() { log "ERROR: $*"; exit 1; }

# ---- Pre-flight checks: refuse to run rather than upload something unsafe ---
for cmd in docker tar age rclone; do
    command -v "$cmd" >/dev/null || fail "'$cmd' not found."
done
[[ -s "$AGE_RECIPIENTS" ]] || fail "age public key file $AGE_RECIPIENTS is missing or empty (see Setup in this script)."
[[ -d "$PROJECT_DIR" ]] || fail "project folder $PROJECT_DIR not found."
[[ "$RETENTION_DAYS" =~ ^[0-9]+$ && "$RETENTION_DAYS" -ge 7 ]] || fail "RETENTION_DAYS must be a number >= 7."

# Private temporary folder, removed on any exit (success, error or Ctrl+C)
WORK_DIR=$(mktemp -d /tmp/backup_autoescola.XXXXXX)
trap 'rm -rf "$WORK_DIR"' EXIT

DUMP_FILE="$WORK_DIR/database.sql"
ARCHIVE="$WORK_DIR/$ARCHIVE_NAME"

# 1. Dump all PostgreSQL databases
#    (no -t flag: a TTY would add \r characters and corrupt the dump)
log "Dumping PostgreSQL from container $DB_CONTAINER..."
docker exec "$DB_CONTAINER" pg_dumpall -c -U "$DB_USER" > "$DUMP_FILE"
[[ -s "$DUMP_FILE" ]] || fail "the database dump is empty."

# 2. Compress the dump and the project folder, encrypting on the fly
#    (the unencrypted archive is never written to disk)
log "Creating encrypted archive $ARCHIVE_NAME..."
tar -czf - -C "$WORK_DIR" database.sql -C "$(dirname "$PROJECT_DIR")" "$(basename "$PROJECT_DIR")" \
    | age -R "$AGE_RECIPIENTS" -o "$ARCHIVE"

# 3. Upload to Google Drive
log "Uploading to $RCLONE_DEST..."
rclone copy "$ARCHIVE" "$RCLONE_DEST"

# 4. Retention: only after a successful upload, and only this script's files
log "Deleting backups older than $RETENTION_DAYS days from $RCLONE_DEST..."
rclone delete "$RCLONE_DEST" --min-age "${RETENTION_DAYS}d" --include "backup_sistema_*"

log "Backup finished successfully."
