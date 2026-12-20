#!/usr/bin/env bash
# ==============================================================================
# Script: s3_download.sh
# Purpose: List and download MySQL backup snapshots from Amazon S3.
#          S3 layout: s3://<bucket>/<prefix>/{hourly,daily,weekly}/<snapshot>.tar.gz
# ==============================================================================

set -euo pipefail

# Ensure restricted environments/cron find aws (/usr/local/bin)
export PATH="/usr/local/mysql/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

CONFIG_FILE="${REPO_ROOT}/config/backup.conf"
if [[ ! -f "${CONFIG_FILE}" ]]; then
    echo "❌ [ERROR] Configuration file not found: ${CONFIG_FILE}"
    exit 1
fi

# shellcheck source=/dev/null
source "${CONFIG_FILE}"

BACKUP_DIR="${BACKUP_DIR:-${REPO_ROOT}/backups}"
S3_BUCKET="${S3_BUCKET:-mano-db-backups}"
S3_PREFIX="${S3_PREFIX:-snapshots}"
S3_REGION="${S3_REGION:-us-east-1}"
AWS_PROFILE="${AWS_PROFILE:-}"
DOWNLOAD_DIR="${BACKUP_DIR}/downloads"

AWS_ARGS=(--region "${S3_REGION}")
if [[ -n "${AWS_PROFILE}" ]]; then
    AWS_ARGS+=(--profile "${AWS_PROFILE}")
fi

show_usage() {
    cat << 'EOF'
Amazon S3 Backup Download Utility

Usage:
  ./s3_download.sh --list [hourly|daily|weekly]   List backups in S3 (all tiers by default)
  ./s3_download.sh latest [hourly|daily|weekly]   Download the newest snapshot (any tier by default)
  ./s3_download.sh <snapshot_filename>            Download a specific snapshot archive

Downloads are saved to backups/downloads/.

Examples:
  ./s3_download.sh --list
  ./s3_download.sh --list weekly
  ./s3_download.sh latest daily
  ./s3_download.sh mano_db_snapshot_2026-12-06_0000_weekly.tar.gz
EOF
}

if [[ $# -eq 0 ]]; then
    show_usage
    exit 1
fi

ACTION="$1"
TIER_FILTER="${2:-}"

if [[ "${ACTION}" != "--help" && "${ACTION}" != "-h" ]]; then
    if ! command -v aws >/dev/null 2>&1; then
        echo "❌ [ERROR] Required command 'aws' not found (PATH=${PATH})."
        exit 1
    fi
fi

if [[ -n "${TIER_FILTER}" && ! "${TIER_FILTER}" =~ ^(hourly|daily|weekly)$ ]]; then
    echo "❌ Unknown tier '${TIER_FILTER}'. Use hourly, daily or weekly."
    exit 1
fi

LIST_URI="s3://${S3_BUCKET}/${S3_PREFIX}/${TIER_FILTER:+${TIER_FILTER}/}"

# Prints the S3 keys of all snapshots under LIST_URI, oldest first.
list_keys() {
    aws "${AWS_ARGS[@]}" s3 ls "${LIST_URI}" --recursive \
        | awk '{print $4}' \
        | grep -E '/mano_db_snapshot_[^/]+\.tar\.gz$' \
        | awk -F/ '{print $NF "\t" $0}' | sort | cut -f2 || true
}

case "${ACTION}" in
    --help|-h)
        show_usage
        exit 0
        ;;
    --list|-l)
        echo "📋 Listing backup snapshots in ${LIST_URI}..."
        aws "${AWS_ARGS[@]}" s3 ls "${LIST_URI}" --recursive --human-readable
        exit 0
        ;;
    latest)
        echo "🔍 Looking up latest snapshot in ${LIST_URI}..."
        KEY="$(list_keys | tail -n 1)"
        if [[ -z "${KEY}" ]]; then
            echo "❌ No backup snapshots found in ${LIST_URI}"
            exit 1
        fi
        ;;
    *)
        NAME="$(basename "${ACTION}")"
        if [[ "${NAME}" =~ _(hourly|daily|weekly)\.tar\.gz$ ]]; then
            KEY="${S3_PREFIX}/${BASH_REMATCH[1]}/${NAME}"
        else
            # Older snapshot names have no tier suffix: search for it.
            KEY="$(list_keys | grep -F "/${NAME}" | tail -n 1 || true)"
            if [[ -z "${KEY}" ]]; then
                echo "❌ Snapshot '${NAME}' not found under ${LIST_URI}"
                exit 1
            fi
        fi
        ;;
esac

mkdir -p "${DOWNLOAD_DIR}"
DESTINATION="${DOWNLOAD_DIR}/$(basename "${KEY}")"
echo "⬇️  Downloading s3://${S3_BUCKET}/${KEY} to ${DESTINATION}..."

if aws "${AWS_ARGS[@]}" s3 cp "s3://${S3_BUCKET}/${KEY}" "${DESTINATION}" --only-show-errors; then
    # aws keeps the S3 upload date. Use today, or the cleanup could delete an old backup right away.
    touch "${DESTINATION}"
    echo "✅ Download complete: ${DESTINATION}"
    echo "👉 Restore it into new databases (live databases are not touched):"
    echo "   ./scripts/restore.sh ${DESTINATION}"
else
    echo "❌ Failed to download snapshot from S3."
    exit 1
fi
