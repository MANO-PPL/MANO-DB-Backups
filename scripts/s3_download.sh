#!/usr/bin/env bash
# ==============================================================================
# Script: s3_download.sh
# Purpose: List and download MySQL backup snapshots from Amazon S3.
# ==============================================================================

set -euo pipefail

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
S3_PREFIX="${S3_PREFIX:-daily}"
S3_REGION="${S3_REGION:-us-east-1}"
AWS_PROFILE="${AWS_PROFILE:-}"

AWS_CMD="aws"
if [[ -n "${AWS_PROFILE}" ]]; then
    AWS_CMD="aws --profile ${AWS_PROFILE}"
fi

mkdir -p "${BACKUP_DIR}/snapshots"

show_usage() {
    cat << 'EOF'
Amazon S3 Backup Download Utility

Usage:
  ./s3_download.sh --list                    List all backups in S3
  ./s3_download.sh latest                    Download the latest backup snapshot from S3
  ./s3_download.sh <snapshot_filename>       Download a specific snapshot archive from S3

Examples:
  ./s3_download.sh --list
  ./s3_download.sh latest
  ./s3_download.sh mano_db_snapshot_2026-08-31_120000.tar.gz
EOF
}

if [[ $# -eq 0 ]]; then
    show_usage
    exit 1
fi

ACTION="$1"

if [[ "${ACTION}" == "--list" || "${ACTION}" == "-l" ]]; then
    echo "📋 Listing backup snapshots in s3://${S3_BUCKET}/${S3_PREFIX}/..."
    ${AWS_CMD} s3 ls "s3://${S3_BUCKET}/${S3_PREFIX}/" --region "${S3_REGION}" --human-readable
    exit 0
fi

if [[ "${ACTION}" == "--help" || "${ACTION}" == "-h" ]]; then
    show_usage
    exit 0
fi

if [[ "${ACTION}" == "latest" ]]; then
    echo "🔍 Looking up latest snapshot in s3://${S3_BUCKET}/${S3_PREFIX}/..."
    LATEST_KEY=$(${AWS_CMD} s3 ls "s3://${S3_BUCKET}/${S3_PREFIX}/" --region "${S3_REGION}" | sort | tail -n 1 | awk '{print $4}')
    
    if [[ -z "${LATEST_KEY}" ]]; then
        echo "❌ No backup snapshots found in s3://${S3_BUCKET}/${S3_PREFIX}/"
        exit 1
    fi
    
    TARGET_SNAPSHOT="${LATEST_KEY}"
else
    TARGET_SNAPSHOT="$(basename "${ACTION}")"
fi

DESTINATION="${BACKUP_DIR}/snapshots/${TARGET_SNAPSHOT}"
echo "⬇️  Downloading s3://${S3_BUCKET}/${S3_PREFIX}/${TARGET_SNAPSHOT} to ${DESTINATION}..."

if ${AWS_CMD} s3 cp "s3://${S3_BUCKET}/${S3_PREFIX}/${TARGET_SNAPSHOT}" "${DESTINATION}" --region "${S3_REGION}"; then
    echo "✅ Download complete: ${DESTINATION}"
    echo "👉 You can now run: ./scripts/restore.sh ${DESTINATION}"
else
    echo "❌ Failed to download snapshot from S3."
    exit 1
fi
