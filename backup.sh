#!/usr/bin/env bash
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
    echo "Please run as root."
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_SH="$SCRIPT_DIR/compose.sh"
BASE="$(basename "$SCRIPT_DIR")"

usage() {
    cat <<EOF
Usage: ${BASE}/backup.sh [--exclude <folder>]...

Archives $BASE into a single .tar.zst on the NAS.
--exclude takes a folder relative to $BASE; repeat it per folder.
Excluded folders are NOT in the archive — keep them mirrored on the NAS
manually with:  rsync -aHAX --delete $BASE/<folder> "\$NAS_DIR/docker/"

Full restore:
  sha256sum -c docker_<timestamp>.tar.zst.sha256
  tar -I 'zstd -T0' -xf docker_<timestamp>.tar.zst -C <parent-of-docker>
  rsync -aHAX "\$NAS_DIR/docker/<folder>" <parent-of-docker>/docker/
EOF
    exit 1
}

TAR_EXCLUDES=()
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage ;;
        --exclude)
            [ $# -ge 2 ] || { echo "--exclude requires a folder"; exit 1; }
            TAR_EXCLUDES+=("--exclude=$BASE/$2")
            shift 2 ;;
        *) echo "Unknown argument: $1"; usage ;;
    esac
done

ENV_FILE="$SCRIPT_DIR/.env"
if [ ! -f "$ENV_FILE" ]; then
    echo "Config file not found: $ENV_FILE"
    echo "It must exist and define NAS_DIR and BACKUP_KEEP, e.g.:"
    echo '  NAS_DIR="/mnt/sangvikh-nas/backup/ai01/docker"'
    echo "  BACKUP_KEEP=1"
    exit 1
fi

# shellcheck disable=SC1090
source "$ENV_FILE"
: "${NAS_DIR:?NAS_DIR must be set in $ENV_FILE}"
: "${BACKUP_KEEP:?BACKUP_KEEP must be set in $ENV_FILE}"

TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
BACKUP_FILE="$NAS_DIR/docker_$TIMESTAMP.tar.zst"

LOG_FILE="$SCRIPT_DIR/backup.log"
: > "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

findmnt -T "$NAS_DIR" >/dev/null || {
    echo "Backup destination is not mounted!"
    exit 1
}

cleanup() {
    status=$?
    if [ "$status" -ne 0 ]; then
        echo "--- FAILED: Complete Docker Stack Backup, $(date) (exit status $status) ---"
        rm -f "$BACKUP_FILE.partial"
        rm -f "$BACKUP_FILE"
        rm -f "$BACKUP_FILE.sha256"
    else
        echo "--- SUCCESS: Complete Docker Stack Backup, $(date) ---"
    fi

    echo
    echo "=============================="
    echo "Starting containers..."
    echo "=============================="
    "$COMPOSE_SH" up -d || true

    exit $status
}
trap cleanup EXIT INT TERM HUP

mkdir -p "$NAS_DIR"

echo "--- START: Complete Docker Stack Backup, $(date) ---"
echo "Backup will be saved to: $BACKUP_FILE"
if [ "${#TAR_EXCLUDES[@]}" -gt 0 ]; then
    echo "Excluding: ${TAR_EXCLUDES[*]}"
fi

# Save currently available images
echo
echo "=============================="
echo "Saving Docker images..."
echo "=============================="
"$SCRIPT_DIR/images/save-images.sh"

# Stop all stacks cleanly
echo
echo "=============================="
echo "Stopping all containers..."
echo "=============================="
"$COMPOSE_SH" down

# Create archive + checksum
echo
echo "=============================="
echo "Creating backup..."
echo "=============================="
tar \
  --anchored \
  --checkpoint=1000 \
  --checkpoint-action='ttyout=>>> tar checkpoint %u%*\r' \
  --totals \
  -cf - \
  -I 'zstd -T0' \
  -C "$(dirname "$SCRIPT_DIR")" \
  "${TAR_EXCLUDES[@]}" \
  "$BASE" \
| tee "$BACKUP_FILE.partial" \
| sha256sum \
| awk -v file="$BACKUP_FILE" '{print $1, "  " file}' \
| tee "$BACKUP_FILE.sha256" > /dev/null

mv "$BACKUP_FILE.partial" "$BACKUP_FILE"

echo "Checksum:"
cat "$BACKUP_FILE.sha256"

echo
echo "=============================="
echo "Pruning old backups (keeping newest $BACKUP_KEEP)..."
echo "=============================="
backups=$(ls -1t "$NAS_DIR"/docker_*.tar.zst 2>/dev/null || true)
echo "$backups" \
    | tail -n +$((BACKUP_KEEP + 1)) \
    | while read -r old_backup; do
        [ -z "$old_backup" ] && continue
        echo "Removing old backup: $old_backup"
        rm -f "$old_backup"
        rm -f "${old_backup}.sha256"
    done
echo "Prune complete"

echo
echo "=============================="
echo "Current backups:"
echo "=============================="
ls -lh "$NAS_DIR"/docker_*.tar.zst 2>/dev/null || echo "None found"
echo
